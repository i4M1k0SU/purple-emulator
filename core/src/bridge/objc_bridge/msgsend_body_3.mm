// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 3 of 9: the special cases that exist only on a device, from the ways a window is shown on.
        // A window built the way 2012 built them -- alloc, initWithFrame:,
        // makeKeyAndVisible -- belongs to no scene, and a scene-based host puts
        // nothing on screen for it. Adopting the host's scene at the moment the
        // guest shows the window is the whole of what it is missing.
        //
        // -setRootViewController: as well as -makeKeyAndVisible, because it comes
        // first and UIKit does real work in it. Setting a root controller runs
        // -addRootViewControllerViewIfPossible, and if that controller already has
        // something presented on it the presentation transition is run *there* --
        // in a window that, until makeKeyAndVisible, still has no scene. A
        // guest may do exactly this, from a thread of its own: it builds an
        // overlay's window, hands it a controller with a modal already up, and
        // UIKit goes
        //
        //     -[UIWindow setRootViewController:]
        //     -[UIPresentationController _presentWithAnimationController:inWindow:...]
        //     -[UISheetPresentationController presentationTransitionWillBegin]
        //     -[UIDropShadowView setContentView:]
        //     objc_setAssociatedObject   <- null
        //
        // and takes the launcher with it, about one launch in four. A window with
        // no scene is not a window this UIKit can transition in, and every real
        // one has had a scene since it was made -- so the fix is to stop being the
        // one place that hands it one late.
#if TARGET_OS_IPHONE
        //
        // And the two other ways a window is shown. -setHidden:NO is one: a
        // window is shown by being unhidden as much as by -makeKeyAndVisible.
        // A -makeKeyAndVisible performed later is the other, because the run
        // loop sends it and this side never sees the send. A guest can make
        // its game window at launch and leave it hidden behind its loading
        // window, and on its first frame unhide it and ask for
        // performSelector:@selector(makeKeyAndVisible) withObject:nil
        // afterDelay:0 -- and with neither adopting, the window had no scene
        // and the loading screen stood for good over a guest that was running.
        const auto performs_show = [&] {
            const CachedSel& later = cachedSelector(cpu.r[2]);
            return later.sel && (SEL)later.sel == @selector(makeKeyAndVisible);
        };
        // A film's window that has come down stays down: see Ios32FilmWindowWentDown.
        if (embedded_ && g_ios32_film_window_went.load(std::memory_order_relaxed) &&
            (strcmp(sel_name, "makeKeyAndVisible") == 0 ||
             strcmp(sel_name, "makeKeyWindow") == 0 ||
             (strcmp(sel_name, "setHidden:") == 0 && (cpu.r[2] & 0xFF) == 0) ||
             (strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0 &&
              performs_show())) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIWindow")) &&
            Ios32IsAFilmsWindowThatWent((UIWindow*)receiver)) {
            forgetReceiverClass();
            NSLog(@"ios32: -[UIWindow %s] of a film's window that has come down; it stays down, as "
                  @"a device's had nothing in it and went with the player", sel_name);
            cpu.r[0] = 0;
            cpu.r[1] = 0;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
        if (embedded_ &&
            (strcmp(sel_name, "makeKeyAndVisible") == 0 ||
             strcmp(sel_name, "setRootViewController:") == 0 ||
             (strcmp(sel_name, "setHidden:") == 0 && (cpu.r[2] & 0xFF) == 0) ||
             (strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0 &&
              performs_show())) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIWindow"))) {
            forgetReceiverClass();
            adoptWindow((void*)receiver);
            // And one it had let go of is the guest's after all, if it is
            // being shown: see takeDownWindowLetGo. Not by the nil that
            // empties it.
            if (!let_go_windows_.empty() &&
                !(sel_name[3] == 'R' && cpu.r[2] == 0))
                windowCameBack((void*)receiver);
            // The key one from the moment it is asked for, when it is the
            // perform (the only one of the four spelt with a 'p'): the guest
            // has already decided, and it reads -keyWindow before the run
            // loop gets round to it.
            if (sel_name[0] == 'p') key_window_ = (void*)receiver;
            // And the launcher told, while the guest is still waiting for the
            // send: on a device this is where UIKit turned a landscape
            // controller's view. See setGuestWindowShownHook.
            if (g_window_shown_hook && strcmp(sel_name, "makeKeyAndVisible") == 0)
                g_window_shown_hook((void*)receiver);
        }
        // Which of them is key, for -[UIApplication keyWindow] to answer with.
        if (embedded_ &&
            (strcmp(sel_name, "makeKeyAndVisible") == 0 ||
             strcmp(sel_name, "makeKeyWindow") == 0) &&
            std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=
                guest_windows_.end()) {
            key_window_ = (void*)receiver;
        }
        // A view hidden before it was initialised. An ad SDK of the era wrote
        // its popup's -init as `[self setHidden:YES]` and only then
        // `[super initWithFrame:]`, and unhid it when an ad came. The era's
        // UIKit kept the flag on the view, where -initWithFrame: left it;
        // today's keeps it on the layer, which a view does not have until it
        // is initialised, so the send did nothing and the popup came up shown
        // -- empty, clear, the size of the screen, and over the guest's own
        // screen, where every tap went to it and it answered none. A popup
        // whose ad never comes is never unhidden, so nothing undid it either.
        //
        // Remembered on the view itself, so the mark goes with it if it is
        // never made, and put on the view the first time it is added or has a
        // view added to it with its layer made, which is as soon as anything
        // can see it: that popup adds its own contents straight after
        // -initWithFrame:. A later -setHidden: on the made view is the guest's
        // word and replaces it. UIView's own -layer and -setHidden:, so a
        // guest's overrides are not run for a question that is ours.
        static const char kHiddenBeforeInit = 0;
        if (!super && !stret && strcmp(sel_name, "setHidden:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {
            static IMP layer_of = class_getMethodImplementation([UIView class], @selector(layer));
            forgetReceiverClass();
            const bool made = ((id (*)(id, SEL))layer_of)((id)receiver, @selector(layer)) != nil;
            const bool hide = (cpu.r[2] & 0xFF) != 0;
            if (!made && hide) {
                objc_setAssociatedObject((id)receiver, &kHiddenBeforeInit, @YES,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                any_hidden_before_init_.store(true, std::memory_order_relaxed);
                static std::atomic<int> said{0};
                if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                    NSLog(@"ios32: a %s was hidden before it was initialised; it is "
                          @"hidden once it is made, as the era's UIKit kept it",
                          nativeClassName(receiver));
                }
            } else if (any_hidden_before_init_.load(std::memory_order_relaxed)) {
                objc_setAssociatedObject((id)receiver, &kHiddenBeforeInit, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        if (!stret && any_hidden_before_init_.load(std::memory_order_relaxed) &&
            (strncmp(sel_name, "addSubview", 10) == 0 ||
             strncmp(sel_name, "insertSubview", 13) == 0)) {
            static IMP layer_of = class_getMethodImplementation([UIView class], @selector(layer));
            static IMP set_hidden =
                class_getMethodImplementation([UIView class], @selector(setHidden:));
            forgetReceiverClass();
            for (id view : {(id)receiver, (id)objectFor(cpu.r[2])}) {
                if (!view || !messageable(view) ||
                    !objc_getAssociatedObject(view, &kHiddenBeforeInit))
                    continue;
                if (((id (*)(id, SEL))layer_of)(view, @selector(layer)) == nil) continue;
                objc_setAssociatedObject(view, &kHiddenBeforeInit, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                ((void (*)(id, SEL, BOOL))set_hidden)(view, @selector(setHidden:), YES);
            }
        }
        // A GL view the guest puts straight into one of its windows, which the
        // launcher's chrome is asked to look at: the sweeps that measure a
        // drawing view against its window run at the launch and when the guest
        // names an orientation, and a view that arrives later than both was
        // never measured -- a cocos2d tutorial, say, that is an EAGLView added
        // to the window long after the menus came up. Once per run loop turn,
        // as the other chrome settles are.
        if (embedded_ && !super && strcmp(sel_name, "addSubview:") == 0 &&
            std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=
                guest_windows_.end()) {
            static Class const metal_layer = objc_getClass("CAMetalLayer");
            id sub = (id)objectFor(cpu.r[2]);
            if (metal_layer && messageable(sub) && [sub isKindOfClass:[UIView class]] &&
                [((UIView*)sub).layer isKindOfClass:metal_layer] && g_chrome_hook &&
                !chrome_settle_pending_) {
                static int told = 0;
                if (told++ < 4)
                    NSLog(@"ios32: the guest put a GL view, %s, straight into its window; the "
                          @"chrome is asked to look at it", object_getClassName(sub));
                chrome_settle_pending_ = true;
                dispatch_async(dispatch_get_main_queue(), ^{
                    chrome_settle_pending_ = false;
                    if (shut_down_ || died_ || !g_chrome_hook) return;
                    g_chrome_hook();
                });
            }
        }

        // Where an image comes from, and whether it arrived. A guest of this era
        // builds its paths with stringByAppendingFormat: and loads them one at a
        // time, and a path that is a character wrong produces nil, an image view
        // with nothing in it, and no other trace at all -- the load is not an
        // error to UIKit. Budgeted, and only for the two selectors that do it.
        if (embedded_ && sel_name && images_traced_ < 400 &&
            (strcmp(sel_name, "imageWithContentsOfFile:") == 0 ||
             strcmp(sel_name, "imageNamed:") == 0 ||
             strcmp(sel_name, "initWithContentsOfFile:") == 0)) {
            ++images_traced_;
            // The name, where it is a framework's string: the argument is the
            // guest's, and anything else is named by its class, which asks it
            // nothing. See framework_object.h.
            id arg = (id)objectFor(interpreter.cpu().r[2]);
            NSLog(@"ios32:    image: [%s %s] %@",
                  nativeClassName(receiver), sel_name,
                  messageable(arg) ? ios32::forTheLog(arg, NSString.class)
                                   : (id)@"(not a string)");
        }

        // Every question the guest asks about which way up it is, on a budget of
        // its own. These are asked once when a menu is built and never again, long
        // after the general trace has been spent, and the answers decide a whole
        // screen's layout -- so they are worth their own few lines.
        if (embedded_ && sel_name && strstr(sel_name, "rientation") &&
            // Not cocos2d's, which its director asks itself once a frame.
            strcmp(sel_name, "deviceOrientation") != 0 &&
            orientation_asked_ < 60) {
            ++orientation_asked_;
            NSLog(@"ios32:    orientation: [%s %s] arg %d from %#x",
                  nativeClassName(receiver), sel_name,
                  (int)interpreter.cpu().r[2], interpreter.cpu().lr() & ~1u);
        }

        // Which way up the guest thinks it is.
        //
        // -[UIDevice orientation] answers UIDeviceOrientationUnknown -- zero --
        // unless something in the process is generating orientation notifications,
        // and nothing here is: the launcher does not need them and the guest, an
        // app of 2010, expects UIKit to have started them for it. Zero is not a
        // harmless "do not know" to code of that era, because the test it is put
        // to is usually UIInterfaceOrientationIsPortrait, which is written as "is
        // it 1 or 2" and answers *no* for unknown. So the guest takes the landscape
        // branch.
        //
        // An SDK's menu that ships both sets of artwork lays itself out to
        // match: asked in a portrait app on a portrait screen it built a
        // 480x320 menu inside the guest's 320x480 window.
        //
        // Answered from the interface orientation, which is the question the guest
        // is really asking -- it wants to know which way its own views are the
        // right way up, not which way the phone is being held. The two differ only
        // for an app that is pinned against the device, and a guest here is pinned
        // by the launcher in any case; see GuestChrome, which turns the window
        // rather than the guest.
        // -[UIApplication statusBarOrientation], which is where an app of this
        // era keeps the answer it set for itself.
        //
        // A landscape app of 2010 turned its own world and told the bar about
        // it -- `setStatusBarOrientation:UIInterfaceOrientationLandscapeRight`
        // during launch -- and then read that value back whenever it had to
        // lay something out. The property is deprecated now and answers the
        // *scene's* orientation, which belongs to the launcher: the guest is
        // pinned and its window is turned instead, so the two disagree by
        // whatever the launcher did.
        //
        // Answered by the host it comes back portrait for a landscape guest,
        // which lays itself out for orientation 1 and then, on the rotation
        // callback that follows, for 0 -- a quarter turn out and squeezed into
        // a square while the scene itself turns the other way.
        //
        // Answered with what the guest set, which is what noteGuestOrientation
        // already remembers for the legacy rotation callbacks and for
        // -[UIDevice orientation] below. Same value in every mouth.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "statusBarOrientation") == 0 &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIApplication"))) {
            ++messages_;
            const int told = hostInterfaceOrientation();
            // Said with where it was asked from, a few times a session: which
            // way up a guest believes it is shows nowhere else.
            if (bar_asks_said_ < 6) {
                ++bar_asks_said_;
                NSLog(@"ios32: -[UIApplication statusBarOrientation] asked from %#x is answered %d",
                      cpu.lr() & ~1u, told);
            }
            returnToGuest(interpreter, (uint32_t)told);
            result.handled = true;
            return result;
        }

        // -[UIApplication statusBarFrame], the rectangle the status bar of
        // the guest's own screen covers. UIKit answers CGRectNull for it now
        // -- {inf, inf, 0, 0} -- and an app delegate that makes room for the
        // bar by setting each view's y to the frame's origin plus its height
        // set it to infinity: every full-screen view it had was off the
        // screen and the window was white. Answered as a device of the era
        // answered it, from the screen and the orientation the guest is told
        // and its own word about the bar; see guestStatusBarFrame.
        //
        // The word is its Info.plist's until it sends -setStatusBarHidden:,
        // which is noted here on its way to UIKit and then stands.
        //
        // And the launcher is told when the word changes, for its own bar: it
        // is hidden over a guest the display's shape that hides its own, and
        // comes back over the guest's own band when the guest shows it. Only
        // a change -- a guest that hides the bar every frame, or one that sends
        // the plist's own word again, says nothing new -- and only for a guest
        // whose bar this decides: iOS 7 ignored it for one whose controllers
        // decide its bar (see guestShowsItsBarToTheHost).
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "setStatusBarHidden:") == 0 ||
             strcmp(sel_name, "setStatusBarHidden:animated:") == 0 ||
             strcmp(sel_name, "setStatusBarHidden:withAnimation:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            const bool showed = guestShowsItsBarToTheHost();
            status_bar_set_hidden_ = (interpreter.cpu().r[2] & 0xff) ? 1 : 0;
            tellTheHostIfItsBarWordChanged(showed);
        }
        // Its style, in either spelling, noted the same way on its way to
        // UIKit: what the launcher's bar looks like where it is laid over the
        // band the guest's own bar covered (see HostStatusBar.look).
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "setStatusBarStyle:") == 0 ||
             strcmp(sel_name, "setStatusBarStyle:animated:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            status_bar_style_set_ = static_cast<int>(interpreter.cpu().r[2]);
        }
        // And -setNeedsStatusBarAppearanceUpdate, which is how a controller of
        // an app built against iOS 7 said its -prefersStatusBarHidden had
        // changed: UIKit asked the controllers again then, and so does this,
        // here and now -- the guest has already changed what the answer is
        // made of, and its turn is held for this send, so the question is not
        // declined as busy. Sent on to UIKit as it came. From a thread of the
        // guest's own, the question is put on the main thread, which is where
        // UIKit is asked anything, with the turn taken there -- one at a time:
        // a guest that sends it every frame from its render thread queues one
        // question, not one a frame. Nothing at all for a guest whose bar the
        // launcher's does not follow (hostBarFollowsTheGuest), which asked
        // nothing of the guest before and asks nothing now.
        if (embedded_ && !stret && strcmp(sel_name, "setNeedsStatusBarAppearanceUpdate") == 0 &&
            hostBarFollowsTheGuest() &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIViewController")) &&
            guestBarIsItsControllers()) {
            if ([NSThread isMainThread]) {
                const bool showed = guestShowsItsBarToTheHost();
                askTheControllersAboutTheBar();
                tellTheHostIfItsBarWordChanged(showed);
            } else if (!bar_ask_pending_.exchange(true)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    bar_ask_pending_ = false;
                    if (shut_down_ || died_ || !hostBarFollowsTheGuest()) return;
                    GuestTurn turn(*this, 0.25);
                    if (!turn.held()) return;
                    // And the bridge, which the turn stopped being: the
                    // questions below are guest calls, and what they read
                    // and write is what the section covers.
                    BridgeSection section(*this);
                    const bool showed = guestShowsItsBarToTheHost();
                    askTheControllersAboutTheBar();
                    tellTheHostIfItsBarWordChanged(showed);
                });
            }
        }
        if (embedded_ && !super && stret && strcmp(sel_name, "statusBarFrame") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            unsigned w = 0, h = 0;
            float r[4];
            const char* bounds = screenBoundsOverride();
            const bool hidden = !guestShowsTheStatusBarNow();
            if (bounds && sscanf(bounds, "%ux%u", &w, &h) == 2 &&
                guestStatusBarFrame(hidden, w, h, hostInterfaceOrientation(),
                                    guestLinkedSdkTold() >= 8.0, r)) {
                CpuState& c = interpreter.cpu();
                memory_.writeBytes(c.r[0], r, sizeof r);
                ++messages_;
                returnToGuest(interpreter, c.r[0]);
                result.handled = true;
                return result;
            }
        }

        // The device set by its own setter. What it does -- the turn, and all the
        // guest is told of it -- it does before the send returns.
        if (embedded_ && !super && !stret && strcmp(sel_name, "setOrientation:") == 0) {
            bool set = false;
            {
                HostCall out(*this);
                set = setsTheDevice((void*)receiver, sel_name, static_cast<int32_t>(cpu.r[2]));
            }
            if (set) {
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }

        if (embedded_ && !super && !stret && strcmp(sel_name, "orientation") == 0 &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIDevice"))) {
            // What UIKit answers here is which way the person is holding the
            // phone, which is not the question the guest is asking. The scene
            // follows the phone only among the orientations a guest's rule
            // allows, and a guest told the phone had turned where the launcher
            // had not turned it would lay its world out sideways inside a
            // window that had not moved. The answer is the orientation the
            // guest's world is being presented in -- or the device's, where a
            // turn of it was told to the guest after its launch -- and the
            // hardware's own reading is only ever reported beside it.
            //
            // The simulator hid this for as long as it was written the other
            // way round. Nothing there generates device orientation
            // notifications, so UIKit answers Unknown and the derived value was
            // the one that got used -- and the build that starts a guest in
            // landscape on the simulator started it portrait on the phone,
            // where UIKit had a real reading to give and it won.
            const UIDeviceOrientation was = ((UIDevice*)receiver).orientation;
            UIDeviceOrientation say;
            // Except a guest that began the notifications and has ended them
            // again, which is a guest that has said in so many words it is
            // done with the device's orientation. The property answers Unknown
            // then, as documented, and the guest's own code is written for it:
            // a guest can end them when its intro film finishes, and on its
            // first frame turn its engine to whatever landscape it is told
            // before the engine exists -- told Unknown, it leaves it alone.
            //
            // And a guest the device has been turned for since its launch is
            // told where the device is: one that turns its own world, told
            // the device alone, hears it here and turns as it decides. See
            // deviceOrientationTold and +theDeviceTurnedTo:from:.
            // Or where the guest has set it itself.
            say = device_orientation_ended_ ? UIDeviceOrientationUnknown
                                            : (UIDeviceOrientation)deviceToldAsItIs();
            // Each *answer*, not each ask. This was said on every send, and a
            // guest that consults its orientation once a frame -- which is the
            // ordinary way an app of this era decides its layout -- turned that
            // into an NSLog per frame for the length of the run. What the line is
            // read for is what this side decided and what UIKit had said, and
            // neither changes between two sends that agree; a pair that has been
            // reported once says nothing new until the phone is turned.
            static long said_say = -2, said_was = -2;
            if ((long)say != said_say || (long)was != said_was) {
                said_say = (long)say;
                said_was = (long)was;
                NSLog(@"ios32:    [UIDevice orientation] -> %ld (UIKit said %ld)",
                      (long)say, (long)was);
            }
            ++messages_;
            returnToGuest(interpreter, static_cast<uint32_t>(say));
            result.handled = true;
            return result;
        }

        // Which kind of device the guest thinks it is on.
        //
        // Every guest here is an iPhone app -- that is the whole of what this
        // runs -- and on an iPad the real UIDevice answers Pad. An app that
        // asks is choosing between two layouts it was shipped with, and only
        // one of them exists: a guest can ask twice while it builds its menu,
        // once before -[UIButton setFrame:] and once before it picks an image.
        // Told Pad, it would take a branch nothing in its bundle answers.
        //
        // Only the guest is told. Everything the host's own UIKit asks for
        // itself -- the keyboard it raises for a text field, the popover it
        // anchors an action sheet in -- it asks the real UIDevice and gets the
        // truth, because none of that comes through here. So the app keeps its
        // phone layout and the system keeps its iPad furniture, which is the
        // arrangement wanted and needs nothing else to hold it.
        //
        // An iPad app and nothing else is the exception, and is told the other
        // thing: it has no phone branch to take, and the one it is pushed down
        // looks for a phone's art its bundle never carried. One such app read
        // through a null that way on its first frame. Such a guest gets the
        // iPad idiom here, the iPad's name from -model, and an iPad's screen --
        // see guestIsPad and guestScreen.
        //
        // And so is a universal app on an iPad, which a real iPad ran as an
        // iPad app: its iPad branch is in its bundle, and told Phone on an iPad
        // it showed its phone layout enlarged. A phone app on an iPad is still
        // told Phone, as iPadOS tells it. See guestRunsAsPadFor.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "userInterfaceIdiom") == 0 &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIDevice"))) {
            ++messages_;
            returnToGuest(interpreter,
                          static_cast<uint32_t>(guestIsPad() ? UIUserInterfaceIdiomPad
                                                             : UIUserInterfaceIdiomPhone));
            result.handled = true;
            return result;
        }
        // And the device's name, which an app of this era checks as often as
        // the idiom -- `[[UIDevice currentDevice].model hasPrefix:@"iPad"]` --
        // answered the same way, so that the two never disagree whatever the
        // host really is.
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "model") == 0 || strcmp(sel_name, "localizedModel") == 0) &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIDevice"))) {
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)(guestIsPad() ? @"iPad" : @"iPhone")));
            result.handled = true;
            return result;
        }

        // The name its owner gave it is the device's to keep.
        if (embedded_ && !super && !stret && strcmp(sel_name, "name") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIDevice"))) {
            ++messages_;
            void* told = (void*)((id (*)(id, SEL))objc_msgSend)((id)receiver, @selector(name));
            returnToGuest(interpreter, handleFor(theSameAgain("UIDevice.name", told)));
            result.handled = true;
            return result;
        }

        // -[UIWebView subviews], whose first element was the scroll view.
        //
        // The -scrollView property arrived in iOS 5. Before it, the way to stop
        // a web view bouncing was [[web subviews] objectAtIndex:0], and that is
        // what a guest writes in its -viewDidLoad. This view is a WKWebView
        // underneath and is built lazily, so at that moment it had no subviews
        // at all: the guest's -objectAtIndex:0 raised "index 0 beyond bounds
        // for empty array" out through viewDidLoad, and the app stopped there.
        //
        // Only the guest is told, which is the point of answering here rather
        // than overriding -subviews on the class. UIKit walks that array for
        // layout, hit testing and drawing, and the scroll view is a subview of
        // the WKWebView rather than of this view -- so an array with it first
        // is the shape the guest expects and a lie to anything that means the
        // real tree. Nothing UIKit asks for itself comes through here.
        //
        // Asking for it builds the view, which is what -scrollView does too.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "subviews") == 0 &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("Ios32WebView"))) {
            UIScrollView* scroll = [(id)receiver scrollView];
            NSMutableArray* out = [NSMutableArray array];
            if (scroll) [out addObject:scroll];
            for (UIView* v in [(UIView*)receiver subviews]) {
                if (v != (UIView*)scroll) [out addObject:v];
            }
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)out));
            result.handled = true;
            return result;
        }

        // -[UIWindow subviews], with the wrapper UIKit built in it taken out.
        //
        // An app of 2010 has no root controller, and adoptGuestRoots gives its
        // window one -- see GuestChrome -- which on a visible iPad window wraps
        // the controller's view in a UITransitionView and a UIDropShadowView of
        // UIKit's own. The wrapper is the window's subview from then on, where
        // the guest's view was. A guest can find its EAGLView as
        // [[[[UIApplication sharedApplication] keyWindow] subviews]
        // objectAtIndex:0] on every tick of its timer: the first tick, before
        // the adoption, got the view and drew a frame, and every one after got
        // the wrapper, which answers none of that view's own methods.
        //
        // Only the guest is told, for the reason the web view's array above
        // is only the guest's: UIKit walks the real tree. Each wrapper stands
        // in for the view it wraps, at the wrapper's index; one that wraps
        // nothing of the guest's is left out.
        //
        // The wrapper's two classes are not in the SDK and are told by name.
        // Published calls come near: the wrapper around the root is the
        // window's subview that the root controller's view is inside
        // (-rootViewController, -isDescendantOfView:). But the same classes
        // hold what is not the root's -- a presented controller's view, and
        // the empty wrapper a full-screen presentation leaves while it is up
        // (see GuestChrome's views to turn) -- and a rule written from the
        // root alone would answer differently there; nothing could show it
        // answers the same, since a Mac Catalyst process without a window,
        // where the checks run, cannot make the window UIKit builds them in.
        // Both are UIView's own subclasses in the simulator runtimes of iOS
        // 16.4 and 27.3 and in Mac Catalyst 26.7; in 16.4 UIDropShadowView is
        // used by -[UIViewController presentViewController:withTransition:
        // completion:], -[UIWindowController transitionViewDidComplete:
        // fromView:toView:removeFromView:] and UISheetPresentationController.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "subviews") == 0 &&
            classDescendsFrom(receiverNativeClass(), [UIWindow class])) {
            static Class transition = objc_getClass("UITransitionView");
            static Class shadow = objc_getClass("UIDropShadowView");
            // And the views UIKit of today puts in a window of its own accord,
            // which a window of 2010 never had: _UITouchFallbackView sits
            // beside the guest's view in every window, and a guest that sends a
            // message of its own to each of its window's subviews stops on it.
            // A private UIKit class is spelled with a leading _UI.
            auto uikits = [](UIView* v) { return uikitPrivateView((const void*)v); };
            forgetReceiverClass();
            NSArray* real = [(UIView*)receiver subviews];
            bool wrapped = false;
            for (UIView* v in real) {
                if ((transition && [v isKindOfClass:transition]) || uikits(v)) wrapped = true;
            }
            if (wrapped) {
                NSMutableArray* out = [NSMutableArray arrayWithCapacity:real.count];
                for (UIView* v in real) {
                    if (uikits(v)) continue;
                    UIView* inner = v;
                    for (int depth = 0; inner && depth < 4 &&
                                        ((transition && [inner isKindOfClass:transition]) ||
                                         (shadow && [inner isKindOfClass:shadow]));
                         ++depth) {
                        // The controller's view if one of them is: a drop
                        // shadow keeps views of its own beside the content.
                        UIView* next = nil;
                        for (UIView* s in inner.subviews) {
                            if ([s.nextResponder isKindOfClass:[UIViewController class]]) {
                                next = s;
                                break;
                            }
                        }
                        if (!next && inner.subviews.count == 1) next = inner.subviews.firstObject;
                        inner = next;
                    }
                    if (inner && !(transition && [inner isKindOfClass:transition]) &&
                        !(shadow && [inner isKindOfClass:shadow])) {
                        [out addObject:inner];
                    }
                }
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)out));
                result.handled = true;
                return result;
            }
        }
#if TARGET_OS_IPHONE
        // A part of a search bar's taken out of it; see Ios32TakesAPartOut.
        if (embedded_ && !super && !stret && strcmp(sel_name, "removeFromSuperview") == 0 &&
            classDescendsFrom(receiverNativeClass(), [UIView class]) && NSThread.isMainThread &&
            Ios32TakesAPartOut((UIView*)receiver)) {
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
#endif
        // And any other view's, for the same reason: UIKit of today puts
        // private views of its own beside the ones an app added -- scroll
        // indicators, touch passthroughs, backgrounds -- and an app of 2010
        // that walks its view's subviews expects to meet only its own and the
        // public ones UIKit had then, which were never spelled with a leading
        // _UI. A guest that sends -setImage: to each subview of its page
        // stopped on a _UITouchPassthroughView. Only the guest is told; UIKit
        // walks the real tree.
        if (embedded_ && !super && !stret && strcmp(sel_name, "subviews") == 0 &&
            classDescendsFrom(receiverNativeClass(), [UIView class])) {
            forgetReceiverClass();
#if TARGET_OS_IPHONE
            NSArray* parts = Ios32PartsOfASearchBar((UIView*)receiver);
            if (!parts && NSThread.isMainThread) parts = Ios32PartsOfAControl((UIView*)receiver);
            if (parts) {
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)parts));
                result.handled = true;
                return result;
            }
#endif
            NSArray* real = [(UIView*)receiver subviews];
            auto uikits = [](UIView* v) { return uikitPrivateView((const void*)v); };
            bool any = false;
            for (UIView* v in real) {
                if (uikits(v)) {
                    any = true;
                    break;
                }
            }
            if (any) {
                NSMutableArray* out = [NSMutableArray arrayWithCapacity:real.count];
                for (UIView* v in real) {
                    if (!uikits(v)) [out addObject:v];
                }
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)[NSArray arrayWithArray:out]));
                result.handled = true;
                return result;
            }
        }

        // -viewWithTag: the same way: a private view's tag is 0 like every
        // view's, so a guest asking for tag 0 -- or for one its own views
        // have not been given yet -- was handed UIKit's own. A guest that finds
        // each page's image view by tag in its scroll view sent -setImage:
        // to a _UITouchPassthroughView. The search is UIKit's order, self and
        // then each subview depth first, with the private views never an
        // answer but still searched through, since a guest view can sit
        // inside one.
        if (embedded_ && !super && !stret && strcmp(sel_name, "viewWithTag:") == 0 &&
            classDescendsFrom(receiverNativeClass(), [UIView class])) {
            const NSInteger tag = static_cast<int32_t>(cpu.r[2]);
            std::function<UIView*(UIView*, int)> find = [&](UIView* v, int depth) -> UIView* {
                const bool uikits = uikitPrivateView((const void*)v);
                if (!uikits && v.tag == tag) return v;
                if (depth > 64) return nil;
                for (UIView* s in v.subviews) {
                    if (UIView* found = find(s, depth + 1)) return found;
                }
                return nil;
            };
            UIView* found = find((UIView*)receiver, 0);
            ++messages_;
            returnToGuest(interpreter, found ? handleFor((void*)found) : 0);
            result.handled = true;
            return result;
        }

        // -[UIFont leading], which meant the line height and now answers zero.
        //
        // Deprecated in iOS 4 in favour of -lineHeight, and deprecated here does
        // not mean unchanged: UIKit returns 0.0 from it on this system while
        // -lineHeight answers 14.32 for the same font. A guest that steps its
        // multi-line captions down the screen by it draws every line at the
        // same y -- one sentence on top of another.
        //
        // An iPhone of iOS 9 answers the two by the SDK the app was linked
        // against, in three tiers (tools/devprobe, fw.fonts.metrics.*, the
        // same app linked against 3.1, 6.1, 7.1 and 9.0), and so are they
        // here (fontLineAnswerFor):
        //   - before iOS 7, both are the era's line height, each part of the
        //     font's height rounded up to a whole point on its own
        //     (eraFontLineHeight): Helvetica at 12 points 15, Arial at 17
        //     21, Hiragino at 12 19, its line gap counted; and -ascender and
        //     -descender are the face's of then (eraFont);
        //   - from iOS 7, -lineHeight is Core Text's, as this system's is,
        //     and -leading the same number: Helvetica at 12 13.8;
        //   - from iOS 9, -leading is the font's own line gap, as this
        //     system's is: 0 for Helvetica and the system font, 0.39 for
        //     Arial at 12, 6 for Hiragino at 12.
        // The two the host answers itself are left to it.
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "leading") == 0 || strcmp(sel_name, "lineHeight") == 0 ||
             strcmp(sel_name, "ascender") == 0 || strcmp(sel_name, "descender") == 0) &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIFont"))) {
            const FontLineAnswer told = fontLineAnswerFor(guestLinkedSdkTold());
            const bool leading = strcmp(sel_name, "leading") == 0;
            UIFont* font = (UIFont*)receiver;
            double answer = 0;
            bool answers = false;
            if (told == FontLineAnswer::kTheEras) {
                const EraFont era = eraFont(font.fontName.UTF8String, font.pointSize,
                                            {font.ascender, font.descender, font.leading});
                answer = sel_name[0] == 'a' ? era.ascender : sel_name[0] == 'd' ? era.descender : eraFontLineHeight(era);
                answers = true;
            } else if (told == FontLineAnswer::kLeadingIsTheLineHeight && leading) {
                answer = font.lineHeight;
                answers = true;
            }
            if (answers) {
                // A CGFloat, so one guest word: the float bits in r0, which is
                // where the ordinary 'f' return puts them too.
                const float height = static_cast<float>(answer);
                uint32_t bits = 0;
                memcpy(&bits, &height, sizeof bits);
                ++messages_;
                returnToGuest(interpreter, bits);
                result.handled = true;
                return result;
            }
        }

        // -compare:options:range: and -compare:options:range:locale: with a range
        // that runs past the end of the receiver.
        //
        // Every string of 2010 was a CFString, and CFStringCompareWithOptions
        // checks the range only in a debug build of CF: it reads the receiver
        // through an inline buffer, and what lies past the end reads as the NUL
        // that ends an 8-bit string's bytes. So the comparison answered, and
        // answered "not the same" -- the receiver's part, then NULs, against the
        // argument. A short string is a tagged pointer now, and
        // -[NSTaggedPointerString getCharacters:range:] raises on that range.
        //
        // A guest that compares the text at a running offset to each part of a
        // word, without looking at the text's length until the end, raises on
        // the first word whose parts are longer than the text it is matched
        // with.
        //
        // Answered as the era did, with the missing part as NULs, which is what
        // the comparison reads up to the first character the argument has not
        // got; that, the in-range part and one NUL more decide it. Only for a
        // host string -- a guest's own subclass answers for itself -- and only
        // for an NSString argument; anything else is sent on as it was.
        //
        // The receiver's class from the runtime when it is a tagged pointer:
        // nativeClassOf reads an isa from memory and has none to read there,
        // so it answers nothing for exactly the strings this is about.
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "compare:options:range:") == 0 ||
             strcmp(sel_name, "compare:options:range:locale:") == 0)) {
            const void* const string_class =
                (reinterpret_cast<uintptr_t>(receiver) >> 63)
                    ? (const void*)object_getClass((id)receiver)
                    : receiverNativeClass();
            const bool host_string = classDescendsFrom(string_class, [NSString class]) &&
                                     !isSynthesisedClass(string_class);
            NSString* const me = (NSString*)receiver;
            forgetReceiverClass();
            const uint64_t length = host_string ? me.length : 0;
            const uint64_t loc = memory_.read<uint32_t>(cpu.sp());
            const uint64_t len = memory_.read<uint32_t>(cpu.sp() + 4);
            id other = host_string ? (id)objectFor(cpu.r[2]) : nil;
            if (host_string && loc + len > length && [other isKindOfClass:[NSString class]]) {
                const bool with_locale = sel_name[strlen("compare:options:range:")] != '\0';
                id locale = with_locale ? (id)objectFor(memory_.read<uint32_t>(cpu.sp() + 8)) : nil;
                const NSStringCompareOptions options = cpu.r[3];
                const uint64_t from = std::min(loc, length);
                NSMutableString* read = [NSMutableString
                    stringWithString:[me substringWithRange:NSMakeRange(from, length - from)]];
                const uint64_t past = std::min<uint64_t>(loc + len - std::max(loc, length),
                                                         ((NSString*)other).length + 1);
                const unichar nul = 0;
                for (uint64_t i = 0; i < past; ++i) [read appendString:[NSString stringWithCharacters:&nul length:1]];
                const NSComparisonResult answer =
                    with_locale ? [read compare:other options:options range:NSMakeRange(0, read.length)
                                         locale:locale]
                                : [read compare:other options:options];
                static std::atomic<int> said{0};
                if (said.fetch_add(1) < 4) {
                    NSLog(@"ios32: -%s given {%llu, %llu} on a string of length %llu; "
                          @"answered %ld as CF did, the part past the end read as NULs",
                          sel_name, (unsigned long long)loc, (unsigned long long)len,
                          (unsigned long long)length, (long)answer);
                }
                ++messages_;
                returnToGuest(interpreter, static_cast<uint32_t>(static_cast<int32_t>(answer)));
                result.handled = true;
                return result;
            }
        }

        // -rangeOfString:options:range: and -rangeOfString:options:range:locale:
        // with a range whose end wraps around 32 bits.
        //
        // A guest that steps one past the end asks for {from, length - from}
        // with from = length + 1, and the length comes out as 0xffffffff.
        // NSMaxRange of that wraps back to the receiver's length in the era's
        // 32-bit NSUInteger, which passed the era's test, and CF searched
        // nothing for a CFIndex length below zero: {NSNotFound, 0}. Today's
        // NSString tests location and length apart and raises. A guest's word
        // wrap can ask for "\n" past the last word of every text it wraps, the
        // first time while its launch builds the window, which then never came.
        //
        // Only a range that wraps and whose wrapped end lies inside the string
        // is answered -- what the era let through. Any other bad range goes on
        // and raises as it did then. A host string only, as for -compare above.
        if (embedded_ && !super && stret &&
            (strcmp(sel_name, "rangeOfString:options:range:") == 0 ||
             strcmp(sel_name, "rangeOfString:options:range:locale:") == 0)) {
            const void* const string_class =
                (reinterpret_cast<uintptr_t>(receiver) >> 63)
                    ? (const void*)object_getClass((id)receiver)
                    : receiverNativeClass();
            const bool host_string = receiver &&
                                     classDescendsFrom(string_class, [NSString class]) &&
                                     !isSynthesisedClass(string_class);
            // stret: r0 the caller's buffer, r1 self, r2 _cmd, r3 the string;
            // the options, then the range's two words, on the stack.
            const uint32_t buf = cpu.r[0];
            const uint64_t loc = memory_.read<uint32_t>(cpu.sp() + 4);
            const uint64_t len = memory_.read<uint32_t>(cpu.sp() + 8);
            forgetReceiverClass();
            const uint64_t length = host_string ? ((NSString*)receiver).length : 0;
            if (host_string && loc + len > 0xFFFFFFFFull &&
                ((loc + len) & 0xFFFFFFFFull) <= length && buf &&
                memory_.isWritable(buf) && static_cast<uint64_t>(buf) + 8 <= memory_.regionEnd(buf)) {
                memory_.write<uint32_t>(buf, 0x7FFFFFFFu);  // the guest's NSNotFound
                memory_.write<uint32_t>(buf + 4, 0u);
                static std::atomic<int> said{0};
                if (said.fetch_add(1) < 4)
                    NSLog(@"ios32: -%s given {%llu, %llu} on a string of length %llu, a range "
                          @"whose end wraps; answered {NSNotFound, 0} as the era did",
                          sel_name, (unsigned long long)loc, (unsigned long long)len,
                          (unsigned long long)length);
                ++messages_;
                returnToGuest(interpreter, buf);  // stret hands the buffer back in r0
                result.handled = true;
                return result;
            }
        }

        // +[AVAudioPlayer new] and -[AVAudioPlayer init], which used to hand back
        // a player with no sound in it and now hand back nothing at all.
        //
        // A guest may build every one of its sound effects this way:
        //
        //     mPlayer = [AVAudioPlayer new];
        //     mPlayer = [mPlayer initWithContentsOfURL:url error:&err];
        //     if (err) { [mPlayer release]; return NO; }
        //
        // -- +new first and the real initialiser written over the top of it, which
        // an app of 2013 could do because -init then returned a live object. It
        // does not now. Measured on this system: +[AVAudioPlayer new] is 0x0,
        // [[AVAudioPlayer alloc] init] is 0x0 and frees the allocation it was
        // given, and only -initWithContentsOfURL:error: and -initWithData:error:
        // build a player at all. So the guest's second message went to nil, the
        // error out-parameter it tests stayed zero, and the failure was
        // completely silent: a nil player, and no sound.
        //
        // Answered by spelling the initialiser that is gone as the one that is
        // still there: a player built from a few frames of silence held in this
        // file. Handing back the bare allocation would be closer to the letter of
        // +new and is not safe -- an uninitialised AVAudioPlayer faults on the
        // first message it is sent, -isPlaying included -- while this one takes
        // every message an effect player gets, answers 0.0 for -duration exactly
        // as an unsourced player did in 2013, and is re-initialised in place by
        // the guest's next message: measured, the second initialiser returns the
        // same pointer with the real duration and plays.
        //
        // AVAudioPlayer itself and not whatever descends from it, unlike the
        // shims above. -init is a selector a guest class may well implement, and
        // pre-empting a guest's own initialiser to hand back silence would be a
        // far worse bug than the one being fixed. A subclass that needed this
        // would say so in the trace, as this one did: "[AVAudioPlayer new]
        // returned nil (raw 0)".
        if (embedded_ && !super && !stret && receiver &&
            (cs.flags & CachedSel::kBareInit)) {
            static Class avaudioplayer = objc_getClass("AVAudioPlayer");
            // A class object's isa is its metaclass, which is how +new is told
            // from -init here without messaging the receiver to ask what it is.
            const void* rc = receiverNativeClass();
            const bool as_class = rc && isRegisteredClass(rc) &&
                                  class_isMetaClass((Class)const_cast<void*>(rc));
            const void* named = as_class ? (const void*)receiver : rc;
            if (avaudioplayer && named == (const void*)avaudioplayer) {
                // +new owes the guest an allocation; -init already has the one it
                // was sent to and only has to survive being asked.
                AVAudioPlayer* made =
                    as_class ? [AVAudioPlayer alloc] : (AVAudioPlayer*)receiver;
                made = [made initWithData:silentAudioAsset() error:nullptr];
                static uint64_t said = 0;
                if (++said <= 4) {
                    NSLog(@"ios32: [AVAudioPlayer %s] -> a silent player (%p); the "
                           "guest's own initialiser goes over the top of it",
                          sel_name, (void*)made);
                }
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)made));
                result.handled = true;
                return result;
            }
        }

        // -parentViewController, as it answered before iOS 5.
        //
        // It used to name whichever controller put this one on screen, a modal
        // presenter included, and that is exactly how an app of this age dismisses
        // itself: [[self parentViewController] dismissModalViewControllerAnimated:
        // YES]. iOS 5 split the two, leaving -parentViewController for containment
        // alone, so for a presented controller it is nil -- and a message to nil
        // is silent: the handler runs perfectly and the screen does not change.
        // iOS 9 answers the presenter still, to an app linked before 5.0 and to
        // no other (fw.parentkey.shown in tools/devprobe).
        //
        // Only when the real answer is nil, so a controller inside a navigation or
        // tab controller still gets the container it is actually in.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "parentViewController") == 0 &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIViewController"))) {
            UIViewController* vc = (UIViewController*)receiver;
            forgetReceiverClass();
            UIViewController* parent = nil;
            {
                const ClimbsParents climbing;  // the one the app said, as well
                parent = vc.parentViewController;
            }
            if (!parent && !aHierarchyIsChecked(guestLinkedSdkTold()))
                parent = vc.presentingViewController;
            if (parent) {
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)parent));
                result.handled = true;
                return result;
            }
        }

        // -nibName of a controller made with -init, whose nib goes by its class's name.
        if (embedded_ && !super && !stret && strcmp(sel_name, "nibName") == 0 &&
            !guestImplements(receiver, "nibName") &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIViewController"))) {
            NSString* name = nil;
            {
                HostCall out(*this);
                name = [(UIViewController*)receiver nibName];
                if (!name) name = nibNameTheGuestIsTold((id)receiver);
            }
            forgetReceiverClass();
            ++messages_;
            returnToGuest(interpreter, name ? handleFor((void*)name) : 0);
            result.handled = true;
            return result;
        }

        // A controller asked to present itself, by the form the guest's years
        // had: [c presentModalViewController:c animated:]. Today's UIKit raises
        // ("Application tried to present modal view controller on itself"), and
        // the rest of the guest's method -- which is where it shows the view
        // some other way -- is never run. The UIKit these guests were written
        // for raised nothing: -presentMoviePlayerViewControllerAnimated: went
        // through this same call, and an app that handed its film controller
        // to itself there shipped and played its film (see the hook on that
        // selector in bindClasses). So nothing is presented, which is what
        // there was to see then, and the send returns. Before the arms below,
        // which would queue it, mark it and restyle it as a presentation.
        // Only the deprecated form: the one with a completion block is newer
        // than that UIKit, and is left to today's answer.
        if (embedded_ && !stret && cpu.r[2] != 0 &&
            strcmp(sel_name, "presentModalViewController:animated:") == 0 &&
            objectFor(cpu.r[2]) == (void*)receiver &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIViewController"))) {
            static int said = 0;
            if (said++ < 3)
                NSLog(@"ios32: [%s %s] with the controller itself; nothing is presented, "
                      @"as nothing was raised for it then",
                      nativeClassName(receiver), sel_name);
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }

        // The dismissal, and the question, for a screen of the host's that was
        // moved to the dialogue window on its way up (see the presentation
        // below, and Ios32SideOf): a composer, a picker, any of them.
        //
        // The guest takes its composer down from the controller it presented
        // it on -- `[self dismissModalViewControllerAnimated:YES]` in the
        // delegate's -mailComposeController:didFinishWithResult:error: is what
        // every sample of the era wrote, and -imagePickerControllerDidCancel:
        // the same -- and that controller has nothing presented on this side,
        // so UIKit would do nothing and the screen would stay up over the game
        // for good. Sent instead to whatever is presenting the screen now,
        // with the guest's own `animated:` and completion. And a guest that
        // asks first whether it has anything up -- -modalViewController,
        // -presentedViewController -- is told about the screen, which is what
        // it would have been told before the move.
        //
        // Only when the guest's controller really has nothing presented of its
        // own, so every ordinary presentation is answered exactly as before.
        // A modal change made while another is still under way.
        //
        // -presentModalViewController:animated: and its dismiss were done when
        // they returned, animated:NO most of all, and code of the era leans on
        // that: dismiss one and present the next on consecutive lines. Today
        // both are transitions that finish later, and one asked for while
        // another is in flight is dropped -- so the screen ends on whichever
        // came first. A guest's loading screen can be presented, its load
        // complete before UIKit has even loaded its view, the loading screen
        // be dismissed and the main menu presented in the same breath -- and
        // the loading screen's own presentation is what finished, over a main
        // menu that was built and animated and never seen. So a change asked
        // for while one is under way, or while earlier ones are still waiting,
        // waits its turn and is made, in order, once the one before is done.
        // Only the two deprecated forms: the completion-block forms are newer
        // than the guests that wrote code this way.
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "presentModalViewController:animated:") == 0 ||
             strcmp(sel_name, "dismissModalViewControllerAnimated:") == 0) &&
            [NSThread isMainThread] &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIViewController")) &&
            !isLauncherController(receiver)) {
            UIViewController* me = (UIViewController*)receiver;
            NSValue* key = [NSValue valueWithNonretainedObject:me];
            forgetReceiverClass();
            if (modalChangeUnderWay(me) || g_modal_queues[key].count) {
                const bool presenting = sel_name[0] == 'p';
                UIViewController* shown =
                    presenting ? (UIViewController*)objectFor(cpu.r[2]) : nil;
                const BOOL animated = (presenting ? cpu.r[3] : cpu.r[2]) != 0;
                if (!presenting ||
                    [shown isKindOfClass:[UIViewController class]]) {
                    // What the guest's windows hold now, so that a view it
                    // adds to one while this waits is above the presentation
                    // when it is made; see laterViewsBackOnTop.
                    const std::shared_ptr<WindowsAsAsked> asked =
                        presenting ? windowsAsAsked(guest_windows_, me) : nullptr;
                    void (^change)(void) = [[^{
                        // The nib's parent taken away first, or a tab bar's
                        // own controller lent out of it, as the arm below does
                        // for a presentation made at once: this one never
                        // passes through it. A guest's screen can be a
                        // navigation controller out of its nib, asked for as
                        // its last modal was going, and UIKit raised that it
                        // had a parent -- out of a main-queue block, which
                        // took the launcher with it. A screen that is also a
                        // tab of the guest's root, taken out of the nib alone,
                        // stayed the tab bar's and was dropped.
                        if (shown) freeForPresentation((void*)shown);
                        if (shown && (shown.parentViewController ||
                                      shown.presentingViewController)) {
                            // And one that is still somebody's, or is already
                            // up, is not made at all: UIKit raises for both,
                            // and out here there is no guest frame to take it.
                            NSLog(@"ios32: a waiting presentation of %s on %s was "
                                  @"dropped: by its turn it had %s %s",
                                  object_getClassName(shown), object_getClassName(me),
                                  shown.parentViewController ? "a parent still,"
                                                             : "been presented already by",
                                  shown.parentViewController
                                      ? object_getClassName(shown.parentViewController)
                                      : object_getClassName(shown.presentingViewController));
                        } else if (shown) {
                            // A screen of the host's goes up on the host's
                            // side at its turn, as one presented at once
                            // does in the arm below; see Ios32SideOf.
                            UIViewController* from = me;
                            UIViewController* host = nil;
                            if (Ios32HostScreensWanted() &&
                                Ios32SideOf(object_getClass(shown), shown) !=
                                    kIos32TheGuestsOwn &&
                                (host = Ios32HostPresenter()) != nil) {
                                Ios32MoveFromTheGuest(shown, me, host,
                                                      "the modal queue at its turn");
                                from = host;
                            } else {
                                Ios32PresentFullScreen(shown);
                                // Marked here as well as where a presentation
                                // is made at once: this one never passes
                                // through that arm. See Ios32MarkGuestPresented.
                                Ios32MarkGuestPresented(shown, me, "the modal queue at its turn");
                            }
                            [from presentViewController:shown
                                               animated:animated
                                             completion:^{ laterViewsBackOnTop(shown, *asked); }];
                        } else {
                            [me dismissViewControllerAnimated:animated completion:nil];
                        }
                    } copy] autorelease];
                    if (!g_modal_queues) g_modal_queues = [[NSMutableDictionary alloc] init];
                    NSMutableArray* queue = g_modal_queues[key];
                    if (!queue) g_modal_queues[key] = queue = [NSMutableArray array];
                    const bool first = queue.count == 0;
                    [queue addObject:change];
                    static std::atomic<uint32_t> said{0};
                    if (said.fetch_add(1, std::memory_order_relaxed) < 6) {
                        NSLog(@"ios32: [%s %s] while a modal change is under way; it "
                              @"waits its turn, as it would have had none to wait for",
                              object_getClassName(me), sel_name);
                    }
                    if (first) {
                        dispatch_async(dispatch_get_main_queue(), ^{ drainModalQueue(me); });
                    }
                    // Answered, as both forms return void. Left on the trap,
                    // the guest asked again for ever and every ask was queued
                    // again: 1.3 million a second in a guest's menu.
                    returnToGuest(interpreter, 0);
                    ++messages_;
                    result.handled = true;
                    return result;
                }
            }
        }
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "dismissModalViewControllerAnimated:") == 0 ||
             strcmp(sel_name, "dismissViewControllerAnimated:completion:") == 0 ||
             strcmp(sel_name, "modalViewController") == 0 ||
             strcmp(sel_name, "presentedViewController") == 0) &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("UIViewController")) &&
            !((UIViewController*)receiver).presentedViewController) {
            forgetReceiverClass();
            UIViewController* now = nil;
            UIViewController* moved = Ios32ScreenMovedFrom(receiver, &now);
            if (moved) {
                if (sel_name[0] == 'd') {
                    if (now) {
                        receiver = now;
                        recv_handle = handleFor((void*)now);
                        cpu.r[recv_reg] = recv_handle;
                    }
                } else {
                    ++messages_;
                    returnToGuest(interpreter, handleFor((void*)moved));
                    result.handled = true;
                    return result;
                }
            }
        }

        // A modal from 2011 covered the screen.
        //
        // Since iOS 13 the default is a sheet, and a sheet is three things at
        // once: laid out 64 points short of the top, drawn with rounded corners
        // over a dimming view, and -- the part that is felt rather than seen --
        // carrying a pan gesture recogniser on the *window* that drags the whole
        // presentation down to dismiss it. A game screen presented that way
        // comes up clipped in a 320x416 panel with the guest's own 320x480
        // background spilling out behind it, and every vertical drag across it
        // is taken by the sheet before the guest's view ever sees a
        // touchesMoved:. Horizontal drags work, and nothing moves up or down.
        //
        // Nothing is being second-guessed by overriding what the guest asked for.
        // On the iPhone of that era *every* presentation style came up full
        // screen: page and form sheets were iPad-only, and UIKit quietly promoted
        // them. Full screen is what the drawing was written against whatever the
        // guest set, so it is set here unconditionally rather than only for the
        // modern default -- a guest that names UIModalPresentationPageSheet got
        // full screen in 2011 too.
        //
        // The share sheet is the exception, and the paragraph below is why.
        if (embedded_ && !super &&
            (strcmp(sel_name, "presentModalViewController:animated:") == 0 ||
             strcmp(sel_name, "presentViewController:animated:completion:") == 0)) {
            void* shown = objectFor(cpu.r[2]);
            // Something that is not a controller at all, which UIKit takes
            // apart as one -- -_viewControllerPresentationDidInitiate sent to
            // whatever it is, and the launcher ended in the forwarding that
            // follows. A guest can present an array this way. Refused, and said,
            // because the guest has already lost the thing it meant to show.
            if (shown && !classDescendsFrom(nativeClassOf(shown),
                                            objc_getClass("UIViewController"))) {
                NSLog(@"ios32: [%s %s] was given %s, which is not a view "
                      @"controller; not presented",
                      object_getClassName(receiver), sel_name, nativeClassName(shown));
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
            if (classDescendsFrom(nativeClassOf(shown),
                                  objc_getClass("UIViewController"))) {
                UIViewController* vc = (UIViewController*)shown;
                // Out of whatever parent its nib or a tab bar gave it, as the
                // era had it: see freeForPresentation, which a presentation
                // that has to wait its turn goes through as well.
                freeForPresentation(shown);
                // The share sheet goes up on the host's side, wherever it came
                // from.
                //
                // Everything else presented here is the guest's own drawing, and
                // the guest's window is where it belongs. A UIActivityViewController
                // is not: UIKit builds every pixel of it, and what the person is
                // reading is this system's own interface, listing this phone's own
                // apps. Presented from the guest's controller it is laid out for
                // the 320 points the guest is told it has and then magnified by the
                // window transform -- soft, and clipped at the bottom by the
                // guest's window, which clips (see adoptWindow): the sheet came
                // up inside the app's rectangle with its last row of icons cut
                // off and the app's own tab bar showing underneath it.
                //
                // So it is presented from the same window the alert and the action
                // sheet are, which is the host's own geometry and the host's own
                // resolution -- see Ios32HostPresenter, and Ios32ShareViewController,
                // which reached the same conclusion from the other direction and
                // whose sheet this now matches. The receiver is swapped rather than
                // the presentation being done here, so the guest's `animated:` and
                // its completion block are marshalled by the ordinary path and run
                // when they always ran.
                //
                // Its style is left alone for the same reason the swap happens.
                // The blanket promotion below is about a controller whose *content*
                // the guest drew for a phone where every modal was full screen;
                // this one is UIKit's own, it brings its own presentation, and on
                // iOS 26 that presentation is a popover on the iPhone as well as on
                // the iPad. A popover needs somewhere to point, and the guest's
                // anchor -- if it set one at all -- names a view in another window,
                // which is the one thing a popover cannot be tied to. So it is
                // anchored to the middle of the presenter with no arrow, for the
                // reason the action sheet is: the row the person tapped is the
                // guest's own drawing and nothing on this side knows where it is.
                // An alert the guest builds itself is UIKit's drawing too.
                //
                // A guest of 2011 raises one with UIAlertView, which this side
                // substitutes with Ios32AlertView and puts up on the host's own
                // window -- which is why every other app's alerts land there. An
                // app of 2016 has no UIAlertView: it builds a UIAlertController
                // and presents it, and that presentation is an ordinary
                // -presentViewController: onto its own controller. So it came up
                // inside the guest's rectangle, laid out for the 320 points the
                // guest is told it has, magnified by the window transform and
                // dimming only the app's own area, while the launcher's bar above
                // it stayed bright.
                //
                // Nothing about it is the guest's drawing -- the guest supplies a
                // title, a message and some button labels, and UIKit draws the
                // rest at this phone's resolution -- so it belongs where the
                // action sheet and the share sheet already go. Same swap, same
                // reason, and the same popover anchoring for the action-sheet
                // style, whose row the person tapped is the guest's own drawing
                // and is not somewhere this side can point at.
                //
                // The mail and message composers are the same thing a third
                // time, and the one the guest has to take down itself. Every
                // pixel of them is MessageUI's -- the compose sheet is another
                // process's view -- and they were the one piece of system
                // interface still put up inside the guest's window, magnified
                // and promoted to full screen with the rest. In that window the
                // compose screen came up and worked, and the sheet that Cancel
                // raises came up and would not take a touch, so the composer
                // could not be closed at all. Put up the way any app of today
                // puts one up -- from an untransformed window, in its own
                // presentation style -- it is what MessageUI expects to be
                // living in. Unlike the other two it does not go away by
                // itself: the guest's delegate dismisses it, from the
                // controller it presented it on, and that controller presents
                // nothing here. So the controller it was moved away from is
                // kept on it, for the dismissal below to find.
                //
                // And every other screen of the host's a guest presents -- the
                // camera and the photo library first, then the rest of
                // Ios32SideOf's list -- the same way as the composers and for
                // the same reasons, with what the composers never needed: a
                // popover pointed across, and the orientation question
                // answered (see Ios32MoveFromTheGuest).
                const Ios32ScreenSide side =
                    Ios32SideOf((Class)const_cast<void*>(nativeClassOf(shown)), vc);
                UIViewController* host = nil;
                if (side != kIos32TheGuestsOwn && (host = Ios32HostPresenter()) != nil) {
                    if (side == kIos32AHostScreen) {
                        Ios32MoveFromTheGuest(vc, (id)receiver, host, sel_name);
                    } else {
                        UIPopoverPresentationController* pop =
                            vc.popoverPresentationController;
                        pop.sourceView = host.view;
                        pop.sourceRect =
                            CGRectMake(CGRectGetMidX(host.view.bounds),
                                       CGRectGetMidY(host.view.bounds), 0, 0);
                        pop.permittedArrowDirections = 0;
                        pop.barButtonItem = nil;
                        // Kept on it too, as a composer is: it goes by itself,
                        // but the guest may take it down, or ask whether it
                        // has it up, as it could on its device. Not under
                        // IOS32_HOST_SCREENS=0, which keeps this arm as it
                        // was.
                        if (Ios32HostScreensWanted()) {
                            objc_setAssociatedObject(vc, &kIos32MovedFrom, (id)receiver,
                                                     OBJC_ASSOCIATION_ASSIGN);
                        }
                    }
                    receiver = host;
                    recv_handle = handleFor((void*)host);
                    cpu.r[recv_reg] = recv_handle;
                } else {
                    Ios32PresentFullScreen(vc);
                    // And marked as the guest's presentation before UIKit is
                    // handed the send, whichever of the two selectors it is:
                    // UIKit's -presentModalViewController:animated: need not
                    // pass through the hooked
                    // -presentViewController:animated:completion:. See
                    // Ios32MarkGuestPresented.
                    if (classDescendsFrom(receiverNativeClass(),
                                          objc_getClass("UIViewController"))) {
                        Ios32MarkGuestPresented(vc, (UIViewController*)receiver, sel_name);
                    }
                    // A screen of the host's that stays in the guest's window
                    // all the same says so: there is no scene in front to put
                    // a dialogue window on. (A camera the guest drew over
                    // says why in Ios32ShowsTheGuestsCamera.)
                    if (side != kIos32TheGuestsOwn) {
                        static std::atomic<uint32_t> said_kept{0};
                        if (said_kept.fetch_add(1, std::memory_order_relaxed) < 8) {
                            NSLog(@"ios32: %s is kept in the guest's window: nothing on screen "
                                  @"can present it on the host's side",
                                  object_getClassName(vc));
                        }
                    }
                }
                // What the screen then needs -- its safe area and its bars --
                // is settled from the swizzle in bindClasses instead, which
                // sees this presentation as well as the ones a storyboard
                // performs without ever crossing the bridge.
            }
        }
        // And a guest's own override of either, going on to super's: the arm
        // above is not for it, and UIKit is handed the presentation by this
        // send just the same. Marked, and nothing else.
        if (embedded_ && super && !stret &&
            (strcmp(sel_name, "presentModalViewController:animated:") == 0 ||
             strcmp(sel_name, "presentViewController:animated:completion:") == 0)) {
            void* shown = objectFor(cpu.r[2]);
            if (shown &&
                classDescendsFrom(nativeClassOf(shown), objc_getClass("UIViewController")) &&
                classDescendsFrom(receiverNativeClass(), objc_getClass("UIViewController"))) {
                Ios32MarkGuestPresented((UIViewController*)shown, (UIViewController*)receiver,
                                        "a send to super");
            }
        }

        // The one-argument openURL:, which is how an app of this age sends someone
        // to a web page. It is still declared -- deprecated since iOS 10 and no
        // further -- so the send resolves and the app has no way to know anything
        // went wrong; a button that opens a site simply does nothing.
        //
        // Said again in today's terms rather than passed through. The replacement
        // is asynchronous and answers a block, which the old one had no way to
        // wait for, so the guest is told YES here: it is what the old call
        // answered whenever a handler existed for the scheme, and the guest's only
        // use for it is deciding whether to show its own failure message.
        // The list of languages the person wants, in the guest's own vocabulary.
        //
        // Foundation's own answer is wrong here twice over. It is filtered down to
        // what the *running app* declares it supports -- and the running app is
        // this launcher, whose ja and en say nothing about what the guest ships.
        // And it carries the modern region qualifier: an app of 2011 compares
        // preferredLanguages[0] against "ja", and today's Foundation hands it
        // "ja-JP", which matches nothing: a guest that does exactly that
        // comes up in English on a Japanese phone.
        //
        // So: the system's own order out of AppleLanguages, bare codes first,
        // deduplicated -- which is what this era was written against. The same
        // reasoning as guestLproj, which already reads AppleLanguages rather than
        // this, and for the same reason: the guest is the app in every sense that
        // matters to a person reading the screen.
        if (!stret && strcmp(sel_name, "preferredLanguages") == 0 &&
            (Class)receiver == objc_getClass("NSLocale")) {
            returnToGuest(interpreter, handleFor((void*)guestLanguages()));
            result.handled = true;
            return result;
        }

        // The same list read the other way round.
        //
        // +[NSLocale preferredLanguages] is the tidy way to ask and not the only
        // one: the key it is computed from is a user default, and an app of this
        // age reads it straight -- it asks NSUserDefaults for AppleLanguages
        // and compares [0] against "ja" to choose between its Japanese artwork
        // and the English copies of it. Today's value is "ja-JP", which matches
        // neither, so the whole app comes up in English on a Japanese phone
        // while its Japanese textures sit unread beside the English ones.
        //
        // Answered for every spelling of the read, because which one a guest uses
        // is a coin toss: -objectForKey:, -arrayForKey: and -stringArrayForKey:
        // all return the same array here.
        if (!stret && !super &&
            (strcmp(sel_name, "objectForKey:") == 0 ||
             strcmp(sel_name, "arrayForKey:") == 0 ||
             strcmp(sel_name, "stringArrayForKey:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSUserDefaults"))) {
            NSString* key = (NSString*)objectFor(cpu.r[2]);
            if (classDescendsFrom(nativeClassOf((const void*)key), NSString.class) &&
                [key isEqualToString:@"AppleLanguages"]) {
                ++messages_;
                returnToGuest(interpreter, handleFor(theSameAgain("AppleLanguages", (void*)guestLanguages())));
                result.handled = true;
                return result;
            }
        }

        // The question an app asks before it opens one, and the reason it is
        // here is the same as openURL:'s. Today's -canOpenURL: answers NO for
        // any scheme the *running app* has not listed in
        // LSApplicationQueriesSchemes, which the launcher has not -- so a guest
        // that checks before it navigates gets NO for its own scheme and never
        // calls openURL: at all. Answered YES for a scheme the guest declares,
        // which is the truth now that openURLInsideTheGuest will deliver it.
        if (!stret && strcmp(sel_name, "canOpenURL:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            NSURL* url = (NSURL*)objectFor(interpreter.cpu().r[2]);
            if ([url isKindOfClass:objc_getClass("NSURL")] && guestClaimsURL((void*)url)) {
                returnToGuest(interpreter, 1);
                result.handled = true;
                return result;
            }
        }

        if (!stret && strcmp(sel_name, "openURL:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            NSURL* url = (NSURL*)objectFor(interpreter.cpu().r[2]);
            if ([url isKindOfClass:objc_getClass("NSURL")]) {
                // Its own scheme first: see openURLInsideTheGuest. YES either
                // way, which is what the old call answered whenever a handler
                // existed -- and here one does, it is the guest.
                // Not while the launcher is walking the app by itself
                // (IOS32_CRAWL, see ios32/GuestCrawler.swift). A crawl presses
                // every button there is, and "rate this app" and "visit our
                // site" leave for the App Store and Safari. That puts another
                // app in front of the launcher: every screenshot after it is
                // of Safari, and the walk goes on pressing a guest nobody can
                // see. The guest is still told YES.
                static const bool crawling = getenv("IOS32_CRAWL") != nullptr;
                if (!openURLInsideTheGuest((void*)url)) {
                    if (crawling) {
                        NSLog(@"ios32: crawl: openURL: %@ refused; the walk stays in the app",
                              url);
                    } else {
                        NSLog(@"ios32: openURL: %@ -> openURL:options:completionHandler:",
                              url);
                        [(UIApplication*)receiver openURL:url options:@{}
                                        completionHandler:nil];
                    }
                }
                returnToGuest(interpreter, 1);
                result.handled = true;
                return result;
            }
        }

        // A target a framework would take a weak reference to, while the
        // object it names is being deallocated.
        //
        // -[UIControl addTarget:action:forControlEvents:] stores its target
        // weakly now. In 2011 it was unsafe_unretained: taking one cost
        // nothing, and an app of that era reconfigures its controls wherever
        // it likes -- including in -dealloc, where the object it hands over is
        // itself. objc_storeWeak on an object in the middle of deallocation is
        // an _objc_fatal and not an exception, so nothing this side can catch
        // it: the launcher goes down with the app.
        //
        // A view released by an autorelease pool drain, whose -dealloc calls
        // -addTarget:action:forControlEvents: with self, is all it takes:
        // libobjc ends the process every time.
        //
        // Dropped rather than forwarded, which is what the era's own semantics
        // amount to: an unsafe_unretained target stored on a dying object is a
        // dangling pointer nobody will ever read, because whatever was about
        // to send to it is going with it. Only while the target *is* that
        // object -- a live target named from inside somebody else's -dealloc
        // is an ordinary call.
        // -[MPRemoteCommand addTarget:action:] now checks the action's
        // signature and raises unless it answers an MPRemoteCommandHandlerStatus
        // or takes a completion handler. The era's actions answer nothing --
        // iOS 7.1's header asked for nothing else -- so a guest's
        // player setup raised out of a block on the main queue.
        // Registered instead as the handler the action stood for: the action
        // is sent the event, and the command is told it succeeded, which is
        // what a void action amounted to then. Recorded so the session's end
        // takes it off the process-wide centre.
        if (!super && !stret && strcmp(sel_name, "addTarget:action:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("MPRemoteCommand"))) {
            id target = (id)objectFor(cpu.r[2]);
            const std::string action_name = guestString(cpu.r[3]);
            if (target && !action_name.empty()) {
                SEL action = sel_registerName(action_name.c_str());
                id kept = [target retain];
                NSInteger (^handler)(id) = ^NSInteger(id event) {
                    if (!g_bridge || g_bridge->shut_down_) return 200;  // CommandFailed
                    ((void (*)(id, SEL, id))objc_msgSend)(kept, action, event);
                    return 0;  // MPRemoteCommandHandlerStatusSuccess
                };
                id token = ((id (*)(id, SEL, id))objc_msgSend)(
                    (id)receiver, sel_registerName("addTargetWithHandler:"), handler);
                if (token) {
                    remote_command_handlers_.push_back({(void*)[(id)receiver retain],
                                                        (void*)[token retain]});
                }
                [kept release];
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }

        // +[NSURLProtocol registerClass:] adds to the process's list, and
        // CFNetwork asks every class on it +canInitWithRequest: before any
        // request anybody here makes. On a device the list ended with the
        // app's process. Here it outlived the session: an app that reads a URL
        // as it starts had no protocol asked about that read on its first
        // launch, and on its second, at the same point, an ad interceptor --
        // the class the first launch registered later on. Noted, and the send
        // goes on as it would have; the session's end unregisters what is still
        // noted.
        if (!super && !stret &&
            (strcmp(sel_name, "registerClass:") == 0 ||
             strcmp(sel_name, "unregisterClass:") == 0)) {
            // To NSURLProtocol or to a subclass of it: the class method is
            // inherited, so a protocol class may register itself.
            static const Class url_protocol = objc_getClass("NSURLProtocol");
            void* cls = object_isClass(receiver) && classDescendsFrom((void*)receiver, url_protocol)
                            ? objectFor(cpu.r[2])
                            : nullptr;
            if (cls && messageable((id)cls) && object_isClass((id)cls)) {
                auto it = std::find(url_protocols_.begin(), url_protocols_.end(), cls);
                if (sel_name[0] == 'r') {
                    if (it == url_protocols_.end()) url_protocols_.push_back(cls);
                } else if (it != url_protocols_.end()) {
                    url_protocols_.erase(it);
                }
            }
        }

        // UIApplication's status bar by key, which raises today; see
        // Ios32StatusBarStandIn.
        if (!super && !stret && strcmp(sel_name, "valueForKey:") == 0 &&
            classDescendsFrom(receiverNativeClass(), [UIApplication class])) {
            id key = (id)objectFor(cpu.r[2]);
            if ([key isKindOfClass:[NSString class]] &&
                ([key isEqualToString:@"statusBar"] || [key isEqualToString:@"_statusBar"] ||
                 [key isEqualToString:@"statusBarWindow"] ||
                 [key isEqualToString:@"_statusBarWindow"])) {
                static int said = 0;
                if (said++ < 4) {
                    NSLog(@"ios32: the guest asked UIApplication for %@ by key; it is "
                          @"given a status bar with no items", key);
                }
                Ios32StatusBarStandIn* bar = [[[Ios32StatusBarStandIn alloc]
                    initWithFrame:CGRectMake(0, 0, 320, 20)] autorelease];
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)bar));
                result.handled = true;
                return result;
            }
        }

        // A store whose model hashes today's Core Data no longer agrees with.
        //
        // An app of this era ships a seed store built by its own Core Data --
        // framework version 251 in one such store -- copies it out of the
        // bundle and opens it with the model it shipped beside it. Today's
        // Core Data computes the entity hashes of that same model differently,
        // so the open fails with NSPersistentStoreIncompatibleVersionHashError
        // and the app, which had never seen it fail, aborts. Only for a store
        // an old framework wrote, which is the one case a hash can drift
        // without the model having changed; there the comparison is switched
        // off with NSIgnorePersistentStoreVersioningOption, the option made for
        // exactly this, by putting it into the options the guest passed.
        if (!super && !stret &&
            strcmp(sel_name, "addPersistentStoreWithType:configuration:URL:options:error:") == 0 &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("NSPersistentStoreCoordinator"))) {
            id type = (id)objectFor(cpu.r[2]);
            id configuration = (id)objectFor(cpu.r[3]);
            const uint32_t url_word = memory_.read<uint32_t>(cpu.sp());
            const uint32_t options_at = cpu.sp() + 4;
            id url = (id)objectFor(url_word);
            id options = (id)objectFor(memory_.read<uint32_t>(options_at));
            if ((!options || [options isKindOfClass:[NSDictionary class]]) &&
                memory_.isWritable(options_at)) {
                forgetReceiverClass();
                if (id use = (id)seedStoreOptions((void*)receiver, (void*)type,
                                                  (void*)configuration, (void*)url,
                                                  (void*)options)) {
                    memory_.write<uint32_t>(options_at, handleFor((void*)use));
                }
            }
        }

        if (!super && !stret &&
            strcmp(sel_name, "addTarget:action:forControlEvents:") == 0 &&
            weakTargetIsDying(cpu.r[2], receiver)) {
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }

        // Stacking one view against another by name only works while the two are
        // siblings. In the guest's day they always were: -[UIWindow
        // setRootViewController:] put that controller's view straight into the
        // window, so `belowSubview:window.rootViewController.view` named a child of
        // the window. UIKit now keeps a controller's view a couple of containers
        // further down, and a sibling that is not one is quietly ignored -- the
        // view is appended instead, which is the top of the stack and the exact
        // opposite of what was asked for. Substituting the receiver's own child
        // that the named view sits inside says the same thing in today's terms.
        // A guest can hide its whole interface behind its GL surface with one
        // such call and bring it back with the mirror image, so reading it wrong
        // leaves one of the two permanently behind the other.
        //
        // And one brought to the front or sent to the back, which UIKit ignores
        // of a view that is no child of the receiver. A search bar has one child, and
        // the other bars tell of views that are no children of theirs: they say themselves
        // where these go; see installTheSearchBarsParts and installTheBarsParts.
        const bool stacks = strcmp(sel_name, "insertSubview:belowSubview:") == 0 ||
                            strcmp(sel_name, "insertSubview:aboveSubview:") == 0;
        if (!stret &&
            (stacks || strcmp(sel_name, "bringSubviewToFront:") == 0 ||
             strcmp(sel_name, "sendSubviewToBack:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView")) &&
            !classDescendsFrom(receiverNativeClass(), objc_getClass("UISearchBar")) &&
            !classDescendsFrom(receiverNativeClass(), objc_getClass("UINavigationBar")) &&
            !classDescendsFrom(receiverNativeClass(), objc_getClass("UIToolbar")) &&
            !classDescendsFrom(receiverNativeClass(), objc_getClass("UITabBar"))) {
            uint32_t& named = cpu.r[stacks ? 3 : 2];
            // Of a class of the app's own as well, whose word is no handle.
            UIView* sibling = (UIView*)objectFor(named);
            if ([sibling isKindOfClass:objc_getClass("UIView")]) {
                UIView* up = sibling;
                while (up && up.superview != (UIView*)receiver) up = up.superview;
                if (up && up != sibling) named = handleFor(up);
#if TARGET_OS_IPHONE
                // The view a page is in, named to itself; see Ios32HolderOfAPageIn.
                if (sibling == (UIView*)receiver && strcmp(sel_name, "bringSubviewToFront:") == 0) {
                    if (UIView* const holder = Ios32HolderOfAPageIn(sibling)) named = handleFor(holder);
                }
#endif
            }
        }

        // Four things UIKit of today refuses by raising and the guest's own
        // UIKit took, each the shape of an app of its era.
        //
        // A placeholder dressed through its private label: KVC on
        // "_placeholderLabel.textColor" (or .font) is how an app of 2012 to
        // 2015 coloured a text field's placeholder, and iOS 13 made it an
        // exception, "Access to UITextField's _placeholderLabel ivar is
        // prohibited" -- a guest's sign-in screen stopped on it. The
        // look is kept on the field and applied as the attributed placeholder,
        // now and whenever the placeholder text is set again, which is what
        // the label kept doing for it.
        static char kIos32PlaceholderLook;
        if (!stret && strcmp(sel_name, "setValue:forKeyPath:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UITextField"))) {
            const void* path_obj = cpu.r[3] ? objectFor(cpu.r[3]) : nullptr;
            NSString* path = path_obj && classDescendsFrom(nativeClassOf(path_obj), [NSString class])
                                 ? (NSString*)path_obj
                                 : nil;
            NSString* attr = [path isEqualToString:@"_placeholderLabel.textColor"]
                                 ? NSForegroundColorAttributeName
                             : [path isEqualToString:@"_placeholderLabel.font"] ? NSFontAttributeName
                                                                                 : nil;
            if (attr) {
                UITextField* field = (UITextField*)receiver;
                id value = cpu.r[2] ? (id)objectFor(cpu.r[2]) : nil;
                NSMutableDictionary* look =
                    [[objc_getAssociatedObject(field, &kIos32PlaceholderLook) mutableCopy] autorelease]
                        ?: [NSMutableDictionary dictionary];
                if (value) look[attr] = value;
                else [look removeObjectForKey:attr];
                objc_setAssociatedObject(field, &kIos32PlaceholderLook, look,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (NSString* text = field.placeholder) {
                    field.attributedPlaceholder =
                        [[[NSAttributedString alloc] initWithString:text attributes:look] autorelease];
                }
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
        if (!stret && strcmp(sel_name, "setPlaceholder:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UITextField")) &&
            !guestImp((void*)receiver, "setPlaceholder:")) {
            if (NSDictionary* look = objc_getAssociatedObject((id)receiver, &kIos32PlaceholderLook)) {
                const void* text_obj = cpu.r[2] ? objectFor(cpu.r[2]) : nullptr;
                NSString* text = text_obj && classDescendsFrom(nativeClassOf(text_obj), [NSString class])
                                     ? (NSString*)text_obj
                                     : nil;
                ((UITextField*)receiver).attributedPlaceholder =
                    text ? [[[NSAttributedString alloc] initWithString:text attributes:look] autorelease]
                         : nil;
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
        // The guest's own word on the shape of a view one of its screens is
        // presented over, which is what is put back if UIKit's dismissal
        // returns the view without its quarter turn. Only while such a shape
        // is kept at all. See Ios32GuestSetAPresentersView.
        if (embedded_ && !stret &&
            g_ios32_presenter_turns.load(std::memory_order_relaxed) > 0 &&
            (strcmp(sel_name, "setTransform:") == 0 || strcmp(sel_name, "setBounds:") == 0 ||
             strcmp(sel_name, "setFrame:") == 0 || strcmp(sel_name, "setCenter:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {
            Ios32GuestSetAPresentersView((id)receiver);
        }
        // The guest's own turn of one of its windows, or of the window a film
        // of its years plays in, which is kept over the launcher's fit; its
        // -setCenter:, which is in the guest's screen and is answered here for
        // a window the launcher has placed; and its -setBounds:, which moves
        // the corner its -frame has there. Asked before a method of a class of
        // the guest's own is looked for, so such a one is left its send, and
        // what it sends to super comes here. See window_places.mm.
        if (embedded_ && !stret && [NSThread isMainThread] &&
            (strcmp(sel_name, "setTransform:") == 0 || strcmp(sel_name, "setCenter:") == 0 ||
             strcmp(sel_name, "setBounds:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIWindow")) &&
            (super || !guestImplements((void*)receiver, sel_name))) {
            UIWindow* const w = (UIWindow*)receiver;
            const bool shown = std::find(guest_windows_.begin(), guest_windows_.end(),
                                         (void*)receiver) != guest_windows_.end();
            if (sel_name[3] == 'T') {
                // One not shown yet is on no list: UIWindow's own, or of a
                // class of the guest's. A window of UIKit's -- the keyboard's,
                // which a guest finds among the application's -- is neither.
                Class const made = (Class)receiverNativeClass();
                const bool its_own = shown || made == [UIWindow class] || isSynthesisedClass((const void*)made);
                Ios32GuestTurnsAWindow((id)receiver, its_own);
                if (its_own) Ios32AGuestTurnsItsWindow(w);
            } else if (shown && Ios32WindowTurnKept()) {
                const uint32_t at = cpu.sp();
                const uint32_t words[2] = {
                    sel_name[3] == 'C' ? cpu.r[2]
                    : memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 8
                        ? memory_.read<uint32_t>(at)
                        : 0x7fc00000u,
                    sel_name[3] == 'C' ? cpu.r[3]
                    : memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 8
                        ? memory_.read<uint32_t>(at + 4)
                        : 0x7fc00000u};
                float two[2];
                memcpy(two, words, sizeof two);
                if (std::isfinite(two[0]) && std::isfinite(two[1])) {
                    if (sel_name[3] == 'B') {
                        Ios32GuestBoundsItsWindow(w, CGSizeMake(two[0], two[1]));
                    } else if (Ios32WindowIsFitted(w)) {
                        {
                            // Outside the section, as the window's frame is set
                            // in msgsend_body_6.mm.
                            HostCall outside(*this);
                            Ios32GuestMovesItsWindow(w, CGPointMake(two[0], two[1]));
                        }
                        ++messages_;
                        returnToGuest(interpreter, 0);
                        result.handled = true;
                        return result;
                    }
                }
            }
        }
        // A turn of a view straight in one of the guest's windows, which may
        // be the panel of a window the launcher keeps upright: asked once the
        // guest is done with it. Only for a guest linked before iOS 8 that
        // was handed the landscape screen, the one kind such a window is
        // kept for, and by UIView's own -superview, which a guest's view
        // does not answer for itself. See Ios32AWindowMayStandUpright.
        if (embedded_ && !stret && screenFollowsOrientation() && screenBoundsUpright() &&
            strcmp(sel_name, "setTransform:") == 0 && [NSThread isMainThread] &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {
            static IMP superview_of =
                class_getMethodImplementation([UIView class], @selector(superview));
            id above = reinterpret_cast<id (*)(id, SEL)>(superview_of)((id)receiver,
                                                                       @selector(superview));
            if (above && std::find(guest_windows_.begin(), guest_windows_.end(), (void*)above) !=
                             guest_windows_.end())
                Ios32AWindowMayStandUpright((UIWindow*)above);
        }
        // A quarter turn the guest gives a view in one of its windows that
        // the launcher turns: the window is placed again once the send has
        // gone, since the launcher turns it back for the landscape of the
        // guest's own turn of the view that fills it. Said in the log, the
        // transform as the guest sent it and the frames it came from, a few
        // times a session. See Ios32AGuestTurnsAView.
        if (embedded_ && !stret && strcmp(sel_name, "setTransform:") == 0 &&
            [NSThread isMainThread] &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {
            const uint32_t at = cpu.sp();
            if (memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 16) {
                const uint32_t words[4] = {cpu.r[2], cpu.r[3], memory_.read<uint32_t>(at),
                                           memory_.read<uint32_t>(at + 4)};
                float m[4];
                memcpy(m, words, sizeof m);
                const bool quarter = fabsf(m[0]) < 1e-3f && fabsf(m[3]) < 1e-3f &&
                                     fabsf(fabsf(m[1]) - 1) < 1e-3f && fabsf(m[1] + m[2]) < 1e-3f;
                // By UIView's own -window, which a guest's view does not
                // answer for itself.
                static IMP window_of =
                    class_getMethodImplementation([UIView class], @selector(window));
                UIWindow* w = quarter ? reinterpret_cast<UIWindow* (*)(id, SEL)>(window_of)(
                                            (id)receiver, @selector(window))
                                      : nil;
                if (w && std::find(guest_windows_.begin(), guest_windows_.end(), (void*)w) !=
                             guest_windows_.end()) {
                    const CGAffineTransform turn = w.transform;
                    if (guest_turns_said_ < 8) {
                        ++guest_turns_said_;
                        NSLog(@"ios32: the guest turns its %s a quarter %s ([%.0f,%.0f,%.0f,%.0f], "
                              @"UIKit's turn for orientation %d) from %#x%s, in a window the "
                              @"launcher turns %s",
                              nativeClassName(receiver), m[1] > 0 ? "clockwise" : "anticlockwise",
                              m[0] + 0.0f, m[1], m[2], m[3] + 0.0f, m[1] > 0 ? 3 : 4,
                              cpu.lr() & ~1u, guestCallChain(cpu.r[7]).c_str(),
                              fabs(turn.b) < 1e-6 ? "not at all"
                              : turn.b > 0         ? "clockwise"
                                                   : "anticlockwise");
                    }
                    Ios32AGuestTurnsAView(w);
                }
            }
        }
        // The guest's own quarter turn of a view the launcher gave its
        // upright window's shape, which takes the shape it had back before
        // the turn arrives. Only once such a shape has been kept at all. The
        // transform is six floats: two in the registers and four where the
        // caller's stack has them. See Ios32AGuestTurnsAViewShapedForItsWindow.
        if (embedded_ && !stret &&
            g_ios32_shaped_for_window.load(std::memory_order_relaxed) &&
            strcmp(sel_name, "setTransform:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {
            const uint32_t at = cpu.sp();
            if (memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 16) {
                const uint32_t words[6] = {cpu.r[2], cpu.r[3], memory_.read<uint32_t>(at),
                                           memory_.read<uint32_t>(at + 4),
                                           memory_.read<uint32_t>(at + 8),
                                           memory_.read<uint32_t>(at + 12)};
                float m[6];
                memcpy(m, words, sizeof m);
                Ios32AGuestTurnsAViewShapedForItsWindow(
                    (id)receiver, CGAffineTransformMake(m[0], m[1], m[2], m[3], m[4], m[5]));
            }
        }
        // A geometry with NaN in it, which a layer refuses -- "CALayer position
        // contains NaN" -- and the guest's day drew nowhere and went on. A
        // guest can place an image view, or a label, by a ratio of an image that
        // has not arrived. The NaN is drawn at zero instead.
        if (!stret && (strcmp(sel_name, "setFrame:") == 0 || strcmp(sel_name, "setBounds:") == 0 ||
                       strcmp(sel_name, "setCenter:") == 0)) {
            int fixed = 0;
            auto clean = [&](uint32_t word) -> uint32_t {
                float f;
                memcpy(&f, &word, 4);
                if (!std::isnan(f)) return word;
                ++fixed;
                return 0;
            };
            cpu.r[2] = clean(cpu.r[2]);
            cpu.r[3] = clean(cpu.r[3]);
            if (sel_name[3] != 'C') {
                for (uint32_t off : {0u, 4u}) {
                    const uint32_t at = cpu.sp() + off;
                    if (memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4)
                        memory_.write<uint32_t>(at, clean(memory_.read<uint32_t>(at)));
                }
            }
            static int said = 0;
            if (fixed && said < 5) {
                ++said;
                NSLog(@"ios32: -[%s %s] with NaN in it; drawn at zero", nativeClassName(receiver),
                      sel_name);
            }
        }
        // Where a view that is left upright in a landscape window goes, which
        // the guest says in the upright window's points: two words in the
        // registers and what is left of them where the stack has them. A view
        // it turns for that window itself is one from then on. See
        // left_upright.mm.
        if (embedded_ && !stret && (one_controller_turned_ || screenFollowsOrientation()) &&
            (strcmp(sel_name, "setFrame:") == 0 || strcmp(sel_name, "setCenter:") == 0 ||
             strcmp(sel_name, "setTransform:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIView")) &&
            (super || !guestImplements((void*)receiver, sel_name))) {
            const int stacked = sel_name[3] == 'C' ? 0 : sel_name[3] == 'F' ? 2 : 4;
            const uint32_t at = cpu.sp();
            if (memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4 * stacked) {
                float words[6] = {0, 0, 0, 0, 0, 0};
                memcpy(words, &cpu.r[2], 8);
                for (int i = 0; i < stacked; ++i) {
                    const uint32_t word = memory_.read<uint32_t>(at + 4 * i);
                    memcpy(&words[2 + i], &word, 4);
                }
                if (stacked == 4) standUprightIfTurnedForIt(receiver, nullptr, words);
                if (keepAControllersViewLevel(receiver, sel_name, words) ||
                    placeAViewLeftUpright(receiver, sel_name, words)) {
                    memcpy(&cpu.r[2], words, 8);
                    for (int i = 0; i < stacked; ++i) {
                        uint32_t word;
                        memcpy(&word, &words[2 + i], 4);
                        memory_.write<uint32_t>(at + 4 * i, word);
                    }
                }
            }
        }
        // And the transform the guest gives the layer of a view this side has
        // turned. See transformUnderATurnOfOurs.
        if (embedded_ && !stret &&
            (strcmp(sel_name, "setTransform:") == 0 || strcmp(sel_name, "setAffineTransform:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("CALayer")) &&
            (super || !guestImplements((void*)receiver, sel_name))) {
            const int floats = sel_name[3] == 'A' ? 6 : 16;
            const uint32_t at = cpu.sp();
            if (memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4 * (floats - 2)) {
                float words[16];
                memcpy(words, &cpu.r[2], 8);
                for (int i = 2; i < floats; ++i) {
                    const uint32_t word = memory_.read<uint32_t>(at + 4 * (i - 2));
                    memcpy(&words[i], &word, 4);
                }
                if (transformUnderATurnOfOurs((void*)receiver, words, floats, true)) {
                    memcpy(&cpu.r[2], words, 8);
                    memory_.writeBytes(at, &words[2], 4 * (floats - 2));
                }
            }
        }
        // A delegate for the pan or pinch a scroll view owns, which UIKit now
        // insists is the scroll view itself and raises over. Left to the
        // scroll view; a guest that sets its own on the pan stopped there.
        if (!stret && strcmp(sel_name, "setDelegate:") == 0 &&
            strncmp(nativeClassName(receiver), "UIScrollView", 12) == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIGestureRecognizer"))) {
            static int said = 0;
            if (said++ < 3)
                NSLog(@"ios32: a delegate for the %s a scroll view owns is left to the scroll view",
                      nativeClassName(receiver));
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        // A view a bar holds is sized by the bar. iOS 26 puts a bar button
        // item's custom view inside a _UITAMICAdaptorView, which sets its frame
        // on every layout pass -- 44 points wide at the least -- and a custom
        // view that sizes itself in its own -layoutSubviews undoes that and
        // asks for the pass again. A custom view that
        // does [super layoutSubviews]; [self sizeToFit] down to 40 points sent
        // the main thread round the two for the rest of the session. A bar
        // of 2012 held a custom view at the size it was given and nothing
        // resized it, so -sizeToFit there left it the size it already had.
        //
        // _UITAMICAdaptorView is not in the SDK and is told by name. It is a
        // UIView subclass UIKit holds views of a bar in: read from the
        // simulator runtimes' UIKitCore, iOS 16.4 uses it in
        // -[_UIButtonBarItemLayout _updateCustomView] and
        // -[_UINavigationBarTitleControl _ensureNecessaryViews], and iOS 27.3
        // there and in -[UISegmentedControl
        // _updateForGlassIfNeededForSuperview:traitCollection:], so a title
        // view held so is left to its bar too. The published tests that come
        // near are not the same one: a UINavigationBar or UIToolbar somewhere
        // above the receiver takes in the views inside a custom view as well,
        // whose own -sizeToFit nothing resizes; and the views the guest gave
        // -initWithCustomView:, -setCustomView: or -setTitleView: would need
        // those sends kept for this alone, and leave out what UIKit holds
        // there of its own accord. Mac Catalyst makes a bar item's view only
        // inside a window, which the checks' process cannot make, so neither
        // could be measured against this.
        if (!stret && strcmp(sel_name, "sizeToFit") == 0 &&
            [(id)receiver isKindOfClass:[UIView class]]) {
            forgetReceiverClass();
            UIView* holder = ((UIView*)receiver).superview;
            if (holder && strcmp(object_getClassName(holder), "_UITAMICAdaptorView") == 0) {
                static int said = 0;
                if (said++ < 3)
                    NSLog(@"ios32: -[%s sizeToFit] inside a bar's adaptor is left to the bar",
                          nativeClassName(receiver));
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
        // A bar button style past the three there are, which UIKit raises over
        // ("Invalid UIBarButtonItemStyle: 9") and the guest's day drew plain.
        if (!stret && (strcmp(sel_name, "initWithTitle:style:target:action:") == 0 ||
                       strcmp(sel_name, "initWithImage:style:target:action:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIBarButtonItem")) &&
            cpu.r[3] > 2) {
            cpu.r[3] = 0;  // UIBarButtonItemStylePlain
        }

        // Presenting nothing, which UIKit refuses ("Application tried to
        // present a nil modal view controller"). The nil is usually a mail
        // composer: -[MFMailComposeViewController init] answers nil here with
        // no mail account set up, and an app that never asked +canSendMail
        // presents that nil, which ended the action that
        // asked. Nothing is presented, which is what there is to present.
        if (!stret && cpu.r[2] == 0 &&
            (strcmp(sel_name, "presentModalViewController:animated:") == 0 ||
             strcmp(sel_name, "presentViewController:animated:completion:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIViewController"))) {
            static int said = 0;
            if (said++ < 3)
                NSLog(@"ios32: [%s %s] with nil; nothing to present", nativeClassName(receiver),
                      sel_name);
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        // -initWithFrame: sent to a button +buttonWithType: already made,
        // which UIKit now refuses ("unsafe to initWithFrame: already
        // initialized UIButton. Use setFrame: instead") and the guest's took
        // as a frame. A guest can build its buttons that way. Only a
        // button of UIKit's own class: a guest subclass's initializer is the
        // guest's.
        if (!stret && strcmp(sel_name, "initWithFrame:") == 0 &&
            receiverNativeClass() == (const void*)objc_getClass("UIButton")) {
            auto word = [&](uint32_t w) {
                float f;
                memcpy(&f, &w, 4);
                return static_cast<CGFloat>(f);
            };
            const CGRect frame = CGRectMake(word(cpu.r[2]), word(cpu.r[3]),
                                            word(memory_.read<uint32_t>(cpu.sp())),
                                            word(memory_.read<uint32_t>(cpu.sp() + 4)));
            id made = nil;
            @try {
                made = [(UIButton*)receiver initWithFrame:frame];
            } @catch (NSException* e) {
                // UIKit's assertion, recognised through the rule; anything
                // else is raised on. See ios32AButtonWasMadeAlready.
                if (!ios32AButtonWasMadeAlready(e)) @throw;
                static int said = 0;
                if (said++ < 3)
                    NSLog(@"ios32: -initWithFrame: on a UIButton already made is taken as -setFrame:");
                [(UIButton*)receiver setFrame:frame];
                made = (id)receiver;
            }
            ++messages_;
            returnToGuest(interpreter, made == (id)receiver ? recv_handle : handleFor((void*)made));
            result.handled = true;
            return result;
        }

        // -setSelectedViewController:nil to a tab bar controller, which iOS 4
        // and 5 took and today's UIKit raises for: "only a view controller in
        // the tab bar controller's list of view controllers can be
        // selected". A guest can empty its tab bar that way on the way to its
        // first-launch welcome -- the selection set to nil, then the list --
        // and the raise ended its launch callback for every new user. Not
        // sent, and answered as the void send it is; the -setViewControllers:
        // that follows leaves the state the era's pair left.
        if (!stret && !super && cpu.r[2] == 0 &&
            strcmp(sel_name, "setSelectedViewController:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UITabBarController"))) {
            forgetReceiverClass();
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 3) {
                NSLog(@"ios32: [%s setSelectedViewController:nil] is not sent: UIKit raises "
                      @"for it now, and took it then",
                      nativeClassName(receiver));
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }

        // A navigation controller pushed onto, or made the root of, another.
        // iPhone OS 3 and 4 took it and showed the inner one's stack, bar and
        // all, inside the outer one's; UIKit of today raises "Pushing a
        // navigation controller is not supported". A guest that builds its root
        // that way in -applicationDidFinishLaunching: stopped there. The
        // inner one goes in as the child of a plain controller instead, which
        // is the same picture and keeps the inner stack the guest's to push on.
        if (!stret && (strcmp(sel_name, "initWithRootViewController:") == 0 ||
                       strcmp(sel_name, "pushViewController:animated:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UINavigationController"))) {
            forgetReceiverClass();
            const void* inner = cpu.r[2] ? objectFor(cpu.r[2]) : nullptr;
            if (inner && classDescendsFrom(nativeClassOf(inner), objc_getClass("UINavigationController"))) {
                // The holder has the inner one as its child and carries the
                // mark; the way back to it is the child's, which UIKit empties
                // when a holder that was popped goes.
                static const char kHolder = 0;
                UINavigationController* nav = (UINavigationController*)inner;
                UIViewController* holder = nav.parentViewController;
                if (holder && !objc_getAssociatedObject(holder, &kHolder)) holder = nil;
                if (!holder) {
                    holder = [[[UIViewController alloc] init] autorelease];
                    [holder addChildViewController:nav];
                    nav.view.frame = holder.view.bounds;
                    nav.view.autoresizingMask =
                        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                    [holder.view addSubview:nav.view];
                    [nav didMoveToParentViewController:holder];
                    holder.title = nav.title ?: nav.topViewController.title;
                    objc_setAssociatedObject(holder, &kHolder, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    NSLog(@"ios32: a %s goes into a navigation controller inside a plain "
                          @"controller, which UIKit allows",
                          object_getClassName((id)inner));
                }
                cpu.r[2] = handleFor((void*)holder);
            }
        }

        // In the guest's day, naming a delegate was the whole of asking to be told
        // how an animation ended: UIKit sent animationWillStart:context: and
        // animationDidStop:finished:context: by those names, and an app that
        // implemented them needed to say nothing else. Now the two messages go only
        // to selectors set explicitly, so a guest that waits to be told waits for
        // ever -- a guest that goes on only when an animation reports itself
        // finished is left frozen under its own effect. The delegate call itself
        // then travels on unchanged.
        //
        // Filled in only where the guest has not said what it wants. A block
        // opens clean and either callback may be named in it, and a guest may
        // name its did-stop selector and *then* the delegate -- the one order
        // the arm below used to destroy. Where the delegate has no
        // animationDidStop:finished:context:, the arm set the did-stop selector
        // to NULL and erased the selector the guest had set one message
        // earlier, and what was to follow the animation never began. Nothing
        // else changes, because an app that relies on by-name delivery names no
        // selector and its flags stay false.
        if (strcmp(sel_name, "beginAnimations:context:") == 0 &&
            receiver == (id)objc_getClass("UIView")) {
            anim_start_named_ = anim_stop_named_ = false;
            anim_transition_view_ = nullptr;
            anim_pumps_at_begin_ = pumps_;
            anim_opened_at_ = CACurrentMediaTime();
            // A block that names no duration means UIKit's own default, not
            // whatever the last one asked for.
            anim_duration_ = 0.0;
        }
        // What UIKit made of the era's transition block, said once it has made
        // it. +setAnimationTransition:forView:cache: is a curl or a flip and
        // an app of this era swaps its whole screen with one; what it turns
        // into now is a CATransition on that view's layer, and the two things
        // that decide whether it looks right -- when it starts and how long it
        // runs -- are visible nowhere else. Done wrong, one page swaps to the
        // next instantly and *then* a translucent curl runs over the page that
        // is already there.
        //
        // Read on the next turn rather than here, because at this point the
        // block has not been committed and the layer carries nothing yet.
        // The duration the guest asked for, which is the one number this side
        // needs to run the transition itself. A double at argument two is in
        // r2:r3 on this architecture, low word first.
        if (strcmp(sel_name, "setAnimationDuration:") == 0 &&
            receiver == (id)objc_getClass("UIView")) {
            uint32_t pair[2] = {cpu.r[2], cpu.r[3]};
            double asked = 0;
            memcpy(&asked, pair, sizeof asked);
            if (asked > 0.01 && asked < 10.0) anim_duration_ = asked;
            static const bool watch = getenv("IOS32_CURLWATCH") != nullptr;
            if (watch)
                NSLog(@"ios32: the guest asked for %g s (r2 %#x r3 %#x)", asked,
                      cpu.r[2], cpu.r[3]);
        }
        if (strcmp(sel_name, "setAnimationTransition:forView:cache:") == 0 &&
            receiver == (id)objc_getClass("UIView")) {
            anim_transition_view_ = objectFor(cpu.r[3]);
            // The era's transition, run from here instead of by UIKit.
            //
            // What UIKit makes of +setAnimationTransition:forView:cache: now is
            // a CATransition on that view's layer, and its outgoing page is the
            // page that has *already arrived*: the guest's block is tight --
            // measured at one to two milliseconds with no run loop turn inside
            // it -- and the swap and the transition go into the same
            // transaction, and still the curl turns a copy of the new page over
            // the new page: the page switches to the next and only then does a
            // shadow sweep across it. Neither the guest's quarter turn nor this
            // file's own measurements were the cause; both were tried and
            // neither changed it.
            //
            // So the picture is taken here, while the old page is still the one
            // on the screen, and UIKit is told there is no transition. At
            // -commitAnimations the picture goes on top of whatever the guest
            // swapped in, and on the turn after that it is taken away under a
            // page curl -- which leaves CoreAnimation with exactly the two
            // states the era's API promised: the old page, and the new one.
            const int kind = (int)cpu.r[2];
            static const bool era_curl =
                !getenv("IOS32_ERACURL") || *getenv("IOS32_ERACURL") != '0';
            UIView* v = (UIView*)anim_transition_view_;
            if (era_curl && kind >= 1 && kind <= 4 && v && v.window &&
                v.bounds.size.width > 1 && v.bounds.size.height > 1) {
                UIGraphicsBeginImageContextWithOptions(v.bounds.size, NO, 0);
                [v drawViewHierarchyInRect:v.bounds afterScreenUpdates:NO];
                UIImage* page = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                if (page) {
                    [anim_curl_page_ release];
                    anim_curl_page_ = [page retain];
                    anim_curl_kind_ = kind;
                    cpu.r[2] = 0;  // UIViewAnimationTransitionNone
                }
            }
            // ...and what it has to make its outgoing picture out of, which
            // is the half that goes wrong. See the commitAnimations arm.
            static const bool curl_watch = getenv("IOS32_CURLWATCH") != nullptr;
            // Not for a transition on no view, which UIKit takes without a
            // word: a guest that names a view it has not made yet passes nil,
            // and the walk below started its list with it and raised.
            if (anim_transition_said_ < 8 && anim_transition_view_) {
                UIView* v = (UIView*)anim_transition_view_;
                NSMutableString* said = [NSMutableString string];
                if (curl_watch)
                for (UIView* sub in v.subviews) {
                    [said appendFormat:@" %s", object_getClassName(sub)];
                    for (UIView* leaf in sub.subviews) {
                        if (![leaf isKindOfClass:UIImageView.class]) continue;
                        UIImageView* iv = (UIImageView*)leaf;
                        [said appendFormat:@"/img(%@ image %@ contents %@)",
                              iv.isAnimating ? @"animating" : @"still",
                              iv.image ? @"yes" : @"nil",
                              iv.layer.contents ? @"yes" : @"nil"];
                    }
                }
                if (curl_watch) NSLog(@"ios32: transition will curl%@", said);
                // The frame an animating image view is showing, copied into
                // the layer's own contents.
                //
                // A page curl draws the *layer tree*, not the glass, and a
                // UIImageView playing an animationImages sequence keeps its
                // frames in a keyframe animation on the layer's contents: the
                // model is empty, so a view whose whole picture is one of
                // those renders as nothing and the curl has a blank page to
                // turn. Measured, not guessed -- the two lines below say the
                // outgoing page pictures at 100% off the glass and 1% off the
                // layer tree in exactly the transitions that look wrong, and
                // 100%/100% in the one that looks right.
                //
                // The running animation still decides what is on screen: a
                // presentation value overrides the model for as long as it
                // lasts. What changes is that anything rendering the tree now
                // finds a picture.
                {
                    NSMutableArray<UIView*>* work = [NSMutableArray arrayWithObject:v];
                    while (work.count) {
                        UIView* one = work.lastObject;
                        [work removeLastObject];
                        [work addObjectsFromArray:one.subviews];
                        if (![one isKindOfClass:UIImageView.class]) continue;
                        UIImageView* iv = (UIImageView*)one;
                        if (iv.layer.contents || !iv.isAnimating) continue;
                        id frame = iv.layer.presentationLayer.contents;
                        if (!frame && iv.animationImages.count)
                            frame = (id)iv.animationImages.firstObject.CGImage;
                        if (frame) iv.layer.contents = frame;
                    }
                }
                // ...and whether the view can be pictured at all, which is the
                // question underneath. A page curl has to draw the page that
                // is going away, and this one comes out blank -- so either
                // UIKit is drawing it at the wrong moment or the view does not
                // draw. Two ways of asking, because they read different
                // things: -drawViewHierarchyInRect: renders what the render
                // server last put on the glass, and -renderInContext: renders
                // the layer tree as the model has it. Reported as the share of
                // the picture that is not transparent, over a small square,
                // which is enough to tell "a page" from "nothing".
                // ...and whether the view can be pictured at all. Behind the
                // switch with the rest, and for a reason worth writing down:
                // -drawViewHierarchyInRect: and -renderInContext: are not free
                // of side effects, and this pair runs *inside* the guest's
                // open animation block. A measurement that can move what it
                // measures does not belong on the path by default.
                if (curl_watch) {
                UIGraphicsBeginImageContextWithOptions(CGSizeMake(32, 32), NO, 1);
                CGContextRef ctx = UIGraphicsGetCurrentContext();
                CGContextScaleCTM(ctx, 32.0 / MAX(v.bounds.size.width, 1),
                                  32.0 / MAX(v.bounds.size.height, 1));
                [v drawViewHierarchyInRect:v.bounds afterScreenUpdates:NO];
                UIImage* shot = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                UIGraphicsBeginImageContextWithOptions(CGSizeMake(32, 32), NO, 1);
                ctx = UIGraphicsGetCurrentContext();
                CGContextScaleCTM(ctx, 32.0 / MAX(v.bounds.size.width, 1),
                                  32.0 / MAX(v.bounds.size.height, 1));
                [v.layer renderInContext:UIGraphicsGetCurrentContext()];
                UIImage* drawn = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                auto ink = [](UIImage* image) {
                    if (!image) return -1;
                    uint8_t px[32 * 32 * 4] = {0};
                    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                    CGContextRef c = CGBitmapContextCreate(
                        px, 32, 32, 8, 32 * 4, space,
                        kCGImageAlphaPremultipliedLast);
                    CGColorSpaceRelease(space);
                    if (!c) return -1;
                    CGContextDrawImage(c, CGRectMake(0, 0, 32, 32), image.CGImage);
                    CGContextRelease(c);
                    int lit = 0;
                    for (int k = 3; k < 32 * 32 * 4; k += 4) lit += px[k] > 8;
                    return lit * 100 / (32 * 32);
                };
                NSLog(@"ios32: the outgoing page pictures as %d%% off the glass, "
                      @"%d%% off the layer tree", ink(shot), ink(drawn));
                }
            }
        }
        // ...and the other end of it: the old page goes on top of the new one
        // now, and comes off under a curl on the turn after.
        if (strcmp(sel_name, "commitAnimations") == 0 &&
            receiver == (id)objc_getClass("UIView") && anim_curl_page_ &&
            anim_transition_view_) {
            UIView* v = (UIView*)anim_transition_view_;
            UIImageView* page = [[[UIImageView alloc]
                initWithImage:(UIImage*)anim_curl_page_] autorelease];
            page.frame = v.bounds;
            page.autoresizingMask =
                UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            page.userInteractionEnabled = NO;
            [anim_curl_page_ release];
            anim_curl_page_ = nullptr;
            [v addSubview:page];
            const int kind = anim_curl_kind_;
            const double seconds = anim_duration_ > 0 ? anim_duration_ : 0.2;
            static const bool watch = getenv("IOS32_CURLWATCH") != nullptr;
            if (watch)
                NSLog(@"ios32: turning the page: transition %d over %.2f s", kind, seconds);
            dispatch_async(dispatch_get_main_queue(), ^{
                Ios32TurnTheEraPage(v, page, kind, seconds);
            });
            // A block that never commits would otherwise leave the old page
            // over the screen for good.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)((seconds + 2) * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (page.superview) [page removeFromSuperview];
            });
        }
        if (strcmp(sel_name, "commitAnimations") == 0 &&
            receiver == (id)objc_getClass("UIView") && anim_transition_view_ &&
            anim_transition_said_ < 8) {
            ++anim_transition_said_;
            const double closed = CACurrentMediaTime();
            UIView* on = (UIView*)anim_transition_view_;
            anim_transition_view_ = nullptr;
            [on retain];
            dispatch_async(dispatch_get_main_queue(), ^{
                CALayer* l = on.layer;
                NSMutableString* said = [NSMutableString string];
                for (NSString* key in l.animationKeys) {
                    CAAnimation* a = [l animationForKey:key];
                    [said appendFormat:@" %@(%@ %.3fs from %.3f)", key,
                          [a isKindOfClass:CATransition.class]
                              ? ((CATransition*)a).type : @"-",
                          a.duration, a.beginTime - CACurrentMediaTime()];
                }
                NSLog(@"ios32: transition on %s %@: sublayers %lu, animations%@",
                      object_getClassName(on), NSStringFromCGRect(on.frame),
                      (unsigned long)l.sublayers.count,
                      said.length ? said : @" none");
                // ...and whether the run loop ran while the block was open,
                // which is the difference between a transition that has an
                // outgoing picture and one that does not. CoreAnimation
                // commits its implicit transaction from a run loop observer:
                // if the turn was lent between -beginAnimations: and
                // -commitAnimations:, the guest's view swap reached the glass
                // before the transition was ever added, and what the curl then
                // turns is the page that is already there.
                // The cached page itself, written out. Whether the snapshot
                // UIKit is curling is the page that is going away or the one
                // that has already arrived is the whole question, and no
                // number answers it -- the picture does.
                if (getenv("IOS32_CURLDUMP") &&
                    CFGetTypeID((CFTypeRef)l.contents) == CGImageGetTypeID()) {
                    UIImage* img = [UIImage imageWithCGImage:(CGImageRef)l.contents];
                    NSString* path = [NSString stringWithFormat:@"%@/Documents/curl-%d.png",
                                      NSHomeDirectory(), anim_transition_said_];
                    [UIImagePNGRepresentation(img) writeToFile:path atomically:YES];
                    NSLog(@"ios32:   the cached page is in %@", path.lastPathComponent);
                }
                CATransform3D t = l.transform;
                NSLog(@"ios32:   layer bounds %@ transform [%.2f %.2f; %.2f %.2f] "
                      @"contents %s, in %s %@",
                      NSStringFromCGRect(l.bounds), t.m11, t.m12, t.m21, t.m22,
                      l.contents ? "yes" : "nil",
                      object_getClassName(on.superview),
                      NSStringFromCGRect(on.superview.bounds));
                NSLog(@"ios32:   the block was open for %.1f ms",
                      (closed - anim_opened_at_) * 1000.0);
                NSLog(@"ios32:   the block was open across %llu pumps",
                      (unsigned long long)(pumps_ - anim_pumps_at_begin_));
                [on release];
            });
        }
        if (strcmp(sel_name, "setAnimationDidStopSelector:") == 0 &&
            receiver == (id)objc_getClass("UIView")) {
            anim_stop_named_ = cpu.r[2] != 0;
        }
        if (strcmp(sel_name, "setAnimationWillStartSelector:") == 0 &&
            receiver == (id)objc_getClass("UIView")) {
            anim_start_named_ = cpu.r[2] != 0;
        }
        if (strcmp(sel_name, "setAnimationDelegate:") == 0 &&
            receiver == (id)objc_getClass("UIView")) {
            id delegate = (id)objectFor(cpu.r[2]);
            SEL start = @selector(animationWillStart:context:);
            SEL stop = @selector(animationDidStop:finished:context:);
            // Only what the delegate actually implements: UIKit sends these
            // unconditionally once named, and a guest that wanted neither would be
            // asked for a method it does not have.
            if (!anim_start_named_) {
                [UIView setAnimationWillStartSelector:
                            [delegate respondsToSelector:start] ? start : NULL];
            }
            if (!anim_stop_named_) {
                [UIView setAnimationDidStopSelector:
                            [delegate respondsToSelector:stop] ? stop : NULL];
            }
        }

        // Which AVCaptureSession the guest has running, taken as it starts.
        //
        // The teardown has to stop it and by then there is nothing to ask: an
        // AVCaptureOutput leads to its connections, a connection to its input
        // ports and a port to its input, and no public step goes back up to the
        // session.
        //
        // By flag and not by name, because this is the path every message the
        // guest sends comes down; see CachedSel. The message travels on unchanged.
        if ((cs.flags & CachedSel::kStartRunning) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("AVCaptureSession"))) {
            forgetReceiverClass();
            nameWeakly(&camera_session_, (void*)receiver);
            // A session this side's camera is in has nothing to start: the
            // device was never real, so neither was the input, and what runs
            // instead is the timer that makes the frames. The message travels
            // on regardless -- a session with no inputs starts and produces
            // nothing, which is what it would have done anyway.
            if (fake_camera_input_) startFakeCamera();
        }


        // Which CMMotionManager the guest has running, taken the same way and for
        // the same reason. Retained, because the guest's own reference goes when
        // the session's objects do and CoreMotion holds only what it was started
        // with.
        if (cs.flags & CachedSel::kStartMotion) {
            if (Class cm = objc_getClass("CMMotionManager")) {
                if (classDescendsFrom(receiverNativeClass(), cm) &&
                    std::find(motion_work_.begin(), motion_work_.end(),
                              (void*)receiver) == motion_work_.end()) {
                    forgetReceiverClass();
                    motion_work_.push_back((void*)[receiver retain]);
                }
            }
        }

        // And the framework singleton it has just handed itself to. Only
        // UIAccelerometer: every other -setDelegate: in an app of this era names
        // an object the guest made, which goes when the session does. This one is
        // +sharedAccelerometer -- the same object the next app will be handed --
        // and it goes on sending accelerometer:didAccelerate: to a guest that is
        // not there any more.
        if ((cs.flags & CachedSel::kSetsDelegate) && !stret && cpu.r[2]) {
            if (Class ua = objc_getClass("UIAccelerometer")) {
                if (classDescendsFrom(receiverNativeClass(), ua)) {
                    const auto entry =
                        std::make_pair((void*)receiver, (void*)sel_registerName(sel_name));
                    if (std::find(singleton_delegates_.begin(),
                                  singleton_delegates_.end(),
                                  entry) == singleton_delegates_.end()) {
                        forgetReceiverClass();
                        [receiver retain];
                        singleton_delegates_.push_back(entry);
                    }
                    // And, where the host has no accelerometer, the readings
                    // it would have been sent. See startLevelAccelerometer.
                    if (strcmp(sel_name, "setDelegate:") == 0 && levelAccelerometerWanted())
                        startLevelAccelerometer();
                }
            }
        }

        // The frame the guest just finished. Both backends answer this selector --
        // the real EAGLContext under OpenGL ES and Ios32MetalContext's under Metal
        // -- so it is the one boundary that means the same thing on both, and one
        // increment on a bit that is already in hand costs nothing on a path this
        // hot. The message travels on unchanged; what reads the counter is the
        // launcher's own sampler, twice a second.
        if (cs.flags & CachedSel::kPresent) {
            presented_.fetch_add(1, std::memory_order_relaxed);
            noteFrameCost();
        }

        // The selector a frame will arrive on. Taken here because this is the one
        // place it is named: a CADisplayLink does not give its target or its
        // selector back, and the guest hands both over exactly once, when it makes
        // the link. See display_sel_ and claimDisplayTick.
        if (cs.flags & CachedSel::kDisplayLinkMake) {
            const CachedSel& target = cachedSelector(cpu.r[3]);
            // CachedSel::name is sel_getName's answer, which libobjc owns for the
            // life of the process -- so the pointer stays good and storing it is a
            // word, not an allocation somebody else may be reading. See
            // display_sel_.
            if (target.name && *target.name) {
                display_sel_.store(target.name, std::memory_order_relaxed);
            }
        }

        // What a guest asks its CADisplayLink to run at, capped at 60.
        //
        // Sixty is what every one of these apps was written against: a frame
        // interval of 1 meant sixty frames a second, and 2 meant thirty. On a
        // 120 Hz panel the same numbers mean twice as fast, and a guest that
        // steps its world once a frame runs at double speed. The phone's own
        // cap is the Info.plist key that would lift it, which the launcher
        // does not set; a tablet has no such key, so the cap is here.
        //
        // Answered here rather than let through, because the cap is not a value
        // this side can write after the guest's own call without knowing which of
        // the two spellings it used: -setFrameInterval: means "one frame every n
        // refreshes" and -setPreferredFramesPerSecond: means what it says, and
        // they overwrite each other. So the rate the guest meant is worked out and
        // clamped, and the clamped rate is what the link is given.
        if ((cs.flags & CachedSel::kDisplayRate) && !stret) {
            id link = (id)objectFor(recv_handle);
            if (link && messageable(link) &&
                classDescendsFrom(nativeClassOf(link), objc_getClass("CADisplayLink"))) {
                const int32_t asked = static_cast<int32_t>(cpu.r[2]);
                int32_t fps;
                if (strcmp(sel_name, "setFrameInterval:") == 0) {
                    // Every n refreshes of a 60 Hz display.
                    fps = 60 / (asked < 1 ? 1 : asked);
                } else {
                    // Zero means "as fast as you can", which is what the cap is
                    // for.
                    fps = (asked <= 0 || asked > 60) ? 60 : asked;
                }
                // The rate the guest means to run at, whether or not it is capped
                // here, because the renderer needs it either way: a frame that is
                // shown as soon as it is ready is shown for however many refreshes
                // happen to be left, and a fixed-rate guest wants each of its
                // frames held the same length of time. See metalGlPresent and
                // ios32GuestFrameRate.
                ios32SetGuestFrameRate(fps);
                [(CADisplayLink*)link setPreferredFramesPerSecond:fps];
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: -%s %d became %d fps, sixty at most",
                          sel_name, asked, fps);
                }
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }

        // -[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:], turned round.
        //
        // The queue the guest hands over is one of ours: a FIFO with no thread
        // behind it, which AVFoundation would nonetheless dispatch frames onto for
        // real. So the delegate it is given is one of ours too, on a host queue
        // that is real -- and the guest's own delegate is called from the pump,
        // where guest code is allowed to run. See deliverCameraFrame.
        //
        // The selector first: asking a receiver what class it is means messaging
        // it, and not everything that reaches here is a host object.
        if (!stret && strcmp(sel_name, "setSampleBufferDelegate:queue:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("AVCaptureVideoDataOutput"))) {
            // Named weakly, as the output names it; see camera_delegate_. A
            // delegate the guest frees without taking it off is not given the
            // next frame, and nor is whatever is made at its address after it.
            void* const delegate = cpu.r[2] ? objectFor(cpu.r[2]) : nullptr;
            nameCameraDelegate(delegate);
            nameWeakly(&camera_output_, (void*)receiver);
            if (delegate && !camera_shim_) {
                Ios32CaptureShim* shim = [Ios32CaptureShim new];
                shim.objcBridge = this;
                camera_shim_ = (void*)shim;
                camera_queue_ = (void*)dispatch_queue_create("ios32.capture",
                                                             DISPATCH_QUEUE_SERIAL);
            }
            // Said aloud, and once, because a delegate that does not implement the
            // callback is reported nowhere else: the frames arrive, the shim takes
            // them, and the guest simply never sees a camera.
            NSLog(@"ios32: capture delegate is %s on guest queue %#x%s",
                  delegate
                      ? nativeClassName(delegate)
                      : "nobody",
                  cpu.r[3],
                  !delegate || guestImp(delegate, kCaptureOutputSel)
                      ? ""
                      : ", which does not implement it");
            [(AVCaptureVideoDataOutput*)receiver
                setSampleBufferDelegate:delegate ? (id)camera_shim_ : nil
                                  queue:delegate ? (dispatch_queue_t)camera_queue_
                                                 : nil];
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }

        // -[AVCaptureVideoDataOutput setVideoSettings:], heard on its way.
        //
        // The pixel format the guest asks for is the one its delegate reads the
        // frames in, and a phone's camera makes them in it. Where the camera is
        // this side's, so must this side: see fakeCameraFormat. The send travels
        // on to the output unchanged.
        if (!stret && strcmp(sel_name, "setVideoSettings:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("AVCaptureVideoDataOutput"))) {
            void* const settings = cpu.r[2] ? objectFor(cpu.r[2]) : nullptr;
            noteCameraSettings(settings && messageable(settings) ? settings : nullptr);
        }
#endif
