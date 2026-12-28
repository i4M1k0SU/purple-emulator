// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 2 of 9: the special cases a selector is flagged for, as far as the ways a window is shown.
    // A path that climbs out of the guest's bundle, before anything below or
    // Foundation reads it: `<bundle>/../Documents/save.plist`, or from the
    // bundle as the current directory "../Documents/save.plist". On a device
    // that was the app's own Documents; the bundle here is a link in the
    // guest's home, and the kernel takes `..` from where the link leads. The C
    // calls fold such a path for themselves; see guestHomeFoldedPath. What a
    // guest's own method is sent is left as it was sent.
    if ((cs.more & CachedSel::kTakesPath) && !stret && receiver && !guest_home_.empty()) {
        const void* from = super ? (const void*)start_class : receiverNativeClass();
        foldPathArguments(cpu, from, (const void*)sel, sel_name);
        if (id folded = (id)foldedPathReceiver((void*)receiver, sel_name)) {
            // The pool's, since a path already standard may answer itself.
            [folded autorelease];
            id answer = ((id (*)(id, SEL))objc_msgSend)(folded, sel);
            ++messages_;
            returnToGuest(interpreter, answer ? handleFor((void*)answer) : 0u);
            result.handled = true;
            return result;
        }
    }
    // Nearly every send matches none of the special cases below, and used to
    // learn that by running every strcmp in them -- 76 ns, measured against
    // a guest's 2,750 selector names. The answer depends only on the
    // selector, which is cached, so it is decided once when the selector is
    // first seen and read here as a bit. See CachedSel::kSpecialCase.
    if (cs.flags & CachedSel::kSpecialCase) {
        // A capacity is a hint, and a negative one meant "none" to the CF of
        // the guest's day: CFIndex is signed, and 32-bit CF took a capacity
        // below zero as no limit at all. The guest's -1 arrives here as
        // 0xffffffff, which widens to four billion, and today's CF aborts on
        // that rather than reserve it -- a guest can size a dictionary as its
        // player count less one before any player exists, and the launcher goes
        // with it. A capacity that is negative as the guest's CFIndex is asked
        // for as none.
        if (!stret && cpu.r[2] >= 0x80000000u &&
            (strcmp(sel_name, "initWithCapacity:") == 0 ||
             strcmp(sel_name, "arrayWithCapacity:") == 0 ||
             strcmp(sel_name, "dictionaryWithCapacity:") == 0 ||
             strcmp(sel_name, "setWithCapacity:") == 0 ||
             strcmp(sel_name, "orderedSetWithCapacity:") == 0 ||
             strcmp(sel_name, "stringWithCapacity:") == 0 ||
             strcmp(sel_name, "dataWithCapacity:") == 0)) {
            static int said = 0;
            if (said++ < 4) {
                NSLog(@"ios32: -%s %#x is negative as a CFIndex; asked for as 0", sel_name,
                      cpu.r[2]);
            }
            cpu.r[2] = 0;
        }
        // Who the request says is asking.
        //
        // CFNetwork builds a default User-Agent out of the *process's* bundle,
        // and the process is the launcher: every guest that does not set one
        // itself -- which is most of them, because on a phone the default was
        // already right -- has been introducing itself to every server it
        // talks to as Purple Emulator. A server that answers by who is asking
        // then answers the wrong question, and a good many servers of this era
        // answer by who is asking.
        //
        // Where it showed was a server this could not have fixed: one that
        // answers 301 to the very URL it was asked for, forever, for any agent
        // with "CFNetwork" in it, and 200 for every other -- so the guest was
        // told its connection failed with "too many redirects". The
        // name a guest sends is its own now, which is right whatever that one
        // server does.
        //
        // The request the framework is given is a copy: the guest keeps the
        // object it made, unedited, and NSURLConnection copies the request
        // anyway.
        if (!super && !stret && cpu.r[2] &&
            (strcmp(sel_name, "connectionWithRequest:delegate:") == 0 ||
             strcmp(sel_name, "initWithRequest:delegate:") == 0 ||
             strcmp(sel_name, "initWithRequest:delegate:startImmediately:") == 0 ||
             strcmp(sel_name, "sendSynchronousRequest:returningResponse:error:") == 0)) {
            id r2 = (id)objectFor(cpu.r[2]);
            if ([r2 isKindOfClass:objc_getClass("NSURLRequest")] &&
                ![(NSURLRequest*)r2 valueForHTTPHeaderField:@"User-Agent"]) {
                if (NSString* agent = (NSString*)guestUserAgent()) {
                    NSMutableURLRequest* named = [(NSURLRequest*)r2 mutableCopy];
                    [named setValue:agent forHTTPHeaderField:@"User-Agent"];
                    // The pool's, as an object made for a caller is: the
                    // table holds it for this turn of the main thread's and
                    // the send may be another thread's.
                    cpu.r[2] = handleFor([named autorelease]);
                }
            }
        }
        // A connection for a file: URL, which the framework no longer makes. See
        // Ios32FileConnection: this is the only place the request and the delegate
        // are both in hand, and the guest is asking for an object it will hold.
        if (!super && !stret &&
            (strcmp(sel_name, "connectionWithRequest:delegate:") == 0 ||
             strcmp(sel_name, "initWithRequest:delegate:") == 0 ||
             strcmp(sel_name, "initWithRequest:delegate:startImmediately:") == 0)) {
            Class conn = objc_getClass("NSURLConnection");
            // The receiver is the class for +connectionWithRequest:delegate: and
            // an instance for the two inits. An object whose class is a metaclass
            // is a class -- asked that way rather than with object_isClass, which
            // authenticates the isa before it reads it and traps where this only
            // wants to know.
            const void* rc = receiverNativeClass();
            const bool a_class =
                rc && isRegisteredClass(rc) && class_isMetaClass((Class)const_cast<void*>(rc));
            const bool is_connection =
                conn && (classDescendsFrom(rc, conn) ||
                         (a_class && classDescendsFrom((const void*)receiver, conn)));
            id req = is_connection ? (id)objectFor(cpu.r[2]) : nil;
            if ([req isKindOfClass:objc_getClass("NSURLRequest")] &&
                [[req URL] isFileURL]) {
                id delegate = cpu.r[3] ? (id)objectFor(cpu.r[3]) : nil;
                Ios32FileConnection* made = [[Ios32FileConnection alloc]
                    initWithRequest:(NSURLRequest*)req
                           delegate:delegate
                             bridge:this];
                // +connectionWithRequest:delegate: and the two-argument init both
                // start at once; the three-argument one is told whether to.
                // The third argument, which on this ABI is at [sp] and not in a
                // register: r0 and r1 are self and _cmd, so r2 and r3 carry the
                // first two and everything after them is on the stack.
                const bool three =
                    strcmp(sel_name, "initWithRequest:delegate:startImmediately:") == 0;
                const bool now =
                    !three || (cpu.sp() && memory_.isMapped(cpu.sp()) &&
                               memory_.read<uint32_t>(cpu.sp()) != 0);
                NSLog(@"ios32: net: GET %@ (read from disk%s)",
                      [[req URL] path], now ? "" : ", when started");
                if (now) [made start];
                ++messages_;
                // +connectionWithRequest:delegate: answers with a connection
                // its caller does not own, and -initWithRequest:... with one
                // it does; see msgSend.
                if (a_class) [made autorelease];
                returnToGuest(interpreter, handleFor((void*)made));
                result.handled = true;
                return result;
            }
        }

        // A padding index the era allowed.
        //
        // -[NSString stringByPaddingToLength:withString:startingAtIndex:]
        // raises "out of range padIndex" when the index is not inside the pad
        // string. A guest may pad with @"0" -- one character -- and pass [self
        // length] - 1 as the index, so every receiver of two characters or more
        // is out of range. Foundation of 2010 did not raise here; the app
        // shipped.
        //
        // Clamped ahead of the send rather than answered from the raise,
        // because both send paths reach this one place and neither can put the
        // arguments back afterwards. Wrapped rather than pinned to zero: what
        // the old implementation did with an index past the end is recorded
        // nowhere, and modulo is the reading under which a one-character pad
        // does the only thing a one-character pad can do -- which is also what
        // pinning would give, for the case that actually occurs.
        if (!super && !stret &&
            strcmp(sel_name,
                   "stringByPaddingToLength:withString:startingAtIndex:") == 0 &&
            [(id)receiver isKindOfClass:[NSString class]]) {
            id pad = (id)objectFor(cpu.r[3]);
            uint32_t at = 0;
            if (cpu.sp() && memory_.isMapped(cpu.sp()))
                at = memory_.read<uint32_t>(cpu.sp());
            const NSUInteger room =
                [pad isKindOfClass:[NSString class]] ? [(NSString*)pad length] : 0;
            // Only when it would have raised. A call whose index is already
            // inside the pad goes the ordinary way, and an empty pad string is
            // left alone: Foundation raises for that too, and nothing here
            // knows what it should answer instead.
            if (room && at >= room) {
                NSString* padded = [(NSString*)receiver
                    stringByPaddingToLength:cpu.r[2]
                                 withString:(NSString*)pad
                            startingAtIndex:at % room];
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: a pad index of %u into a %lu-character "
                          @"string, which this era allowed; wrapped",
                          at, (unsigned long)room);
                }
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)padded));
                result.handled = true;
                return result;
            }
        }

        // The synchronous spelling of the same thing.
        if (!super && !stret &&
            strcmp(sel_name, "sendSynchronousRequest:returningResponse:error:") == 0) {
            id req = (id)objectFor(cpu.r[2]);
            if ([req isKindOfClass:objc_getClass("NSURLRequest")] &&
                [[req URL] isFileURL]) {
                NSData* data = [NSData dataWithContentsOfURL:[req URL]
                                                     options:NSDataReadingMappedIfSafe
                                                       error:nil];
                NSLog(@"ios32: net: GET %@ (read from disk, %lu bytes)",
                      [[req URL] path], (unsigned long)data.length);
                // No response is written as nil, where no error is left alone.
                if (cpu.r[3]) {
                    NSURLResponse* resp = data ? [[[NSURLResponse alloc]
                        initWithURL:[req URL]
                           MIMEType:@"application/octet-stream"
                        expectedContentLength:(NSInteger)data.length
                       textEncodingName:nil] autorelease] : nil;
                    memory_.write<uint32_t>(cpu.r[3], handleFor((void*)resp));
                }
                if (cpu.sp() && !data) {
                    const uint32_t out = memory_.read<uint32_t>(cpu.sp());
                    if (out && memory_.isMapped(out)) {
                        memory_.write<uint32_t>(out, handleFor((void*)Ios32FileLoadingError([req URL])));
                    }
                }
                ++messages_;
                returnToGuest(interpreter, data ? handleFor((void*)data) : 0);
                result.handled = true;
                return result;
            }
        }

        // GameKit's GKSession, which finds the phones near it that run the
        // same game by Bonjour, under a service type it makes of the session
        // ID (gkSessionServiceType). No session ID -- nil or empty -- is
        // GameKit's main bundle's identifier ("If sessionID = nil then the
        // GKSession will use the app bundle identifier", GKSession.h), and a
        // device's main bundle was the game's: two phones running a game met
        // under its type. GameKit's main bundle is the launcher's here, so the
        // guest would advertise and browse under Purple Emulator's and find
        // only another Purple Emulator. It is handed the guest's own bundle
        // identifier instead, in r2, and the send goes on as it came: what the
        // session answers the guest with is GameKit's. The display name is
        // left as it came: a nil one is the device's name, which is the same
        // whichever bundle asks.
        //
        // And a line every time a session is made, saying the type and whether
        // the launcher's NSBonjourServices lists it: a device refuses a type
        // it does not list, and nothing the guest is told says so. See
        // bonjour_types.h.
        //
        // Only where the send reaches GameKit's own method: a class of the
        // guest's below GKSession that has the init itself is handed what the
        // guest passed, and its [super initWithSessionID:...] is the send that
        // is looked at.
        if (!stret && strcmp(sel_name, "initWithSessionID:displayName:sessionMode:") == 0 &&
            receiver && classDescendsFrom(receiverNativeClass(), objc_getClass("GKSession"))) {
            bool guests = false;
            for (Class c = super ? start_class : (Class)const_cast<void*>(receiverNativeClass());
                 c && !guests; c = class_getSuperclass(c))
                guests = guest_imps_.count({(const void*)c, (const void*)sel}) != 0;
            if (!guests) {
                const uint32_t asked = cpu.r[2];
                id given = asked ? (id)objectFor(asked) : nil;
                const char* text = frameworkUTF8(given);
                const bool none = !asked || (text && !*text);
                NSString* own = none && guestBundle() ? [(NSBundle*)guestBundle() bundleIdentifier] : nil;
                std::string session, whose;
                if (none && own.length) {
                    cpu.r[2] = handleFor((void*)own);
                    session = own.UTF8String;
                    whose = asked ? " (the guest's bundle identifier, for the empty session ID it passed)"
                                  : " (the guest's bundle identifier, for the nil session ID it passed)";
                } else if (none) {
                    const char* launcher = NSBundle.mainBundle.bundleIdentifier.UTF8String;
                    session = launcher ? launcher : "";
                    whose = " (the launcher's bundle identifier: the guest passed none, and its bundle "
                            "has no identifier)";
                } else if (text) {
                    session = text;
                }
                // GKSessionModeServer advertises, GKSessionModeClient browses
                // and GKSessionModePeer does both. The mode is the stack's
                // first word.
                const uint32_t mode = cpu.sp() && memory_.isMapped(cpu.sp())
                                          ? memory_.read<uint32_t>(cpu.sp())
                                          : 0xFFFFFFFFu;
                static const char* const kModes[] = {"server", "client", "peer"};
                static const char* const kDoes[] = {"advertises", "browses for",
                                                    "advertises and browses for"};
                const std::string mode_name = mode < 3 ? kModes[mode] : std::to_string(mode);
                if (none || text) {
                    NSLog(@"ios32: %s",
                          bonjourTypeLine("GKSession \"" + session + "\"" + whose + ", mode " +
                                              mode_name + ",",
                                          mode < 3 ? kDoes[mode] : "advertises or browses for",
                                          gkSessionServiceType(session))
                              .c_str());
                    // A session made may put up the system's local network
                    // prompt -- whether today's GameKit goes on the network
                    // before -setAvailable: has not been seen. See
                    // noteGuestBonjourUse.
                    noteGuestBonjourUse("-[GKSession initWithSessionID:displayName:sessionMode:]",
                                        gkSessionServiceType(session), false);
                } else {
                    NSLog(@"ios32: GKSession with a session ID that is a %s, not asked, mode %s: "
                          @"which Bonjour type it advertises or browses for is not said",
                          given ? object_getClassName(given) : "word that names no object",
                          mode_name.c_str());
                }
            }
        }
        // The same question of Foundation's Bonjour, by the type a guest
        // names: a type the launcher's NSBonjourServices does not list is
        // refused on a device. Said once a type, and the send goes on as it
        // came. A resolve is not asked about: what a device does of one has
        // not been measured.
        if (!stret && strcmp(sel_name, "initWithDomain:type:name:port:") == 0 && receiver &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSNetService"))) {
            if (const char* type = frameworkUTF8((id)objectFor(cpu.r[3])))
                sayUnlistedBonjourType("-[NSNetService initWithDomain:type:name:port:]", "advertises",
                                       type);
        }
#if TARGET_OS_IPHONE
        // What is behind a table's cell. See cell_grounds.mm.
        if (!stret && receiver &&
            (strcmp(sel_name, "setBackgroundColor:") == 0 || strcmp(sel_name, "setBackgroundView:") == 0)) {
            const void* const its = receiverNativeClass();
            Class own = classDescendsFrom(its, UITableViewCell.class) ? UITableViewCell.class
                        : classDescendsFrom(its, UITableView.class)   ? UITableView.class
                                                                      : nil;
            Class from = super ? start_class : (Class)const_cast<void*>(its);
            if (own && class_getMethodImplementation(from, sel) == class_getMethodImplementation(own, sel)) {
                void* const value = const_cast<void*>((const void*)objectFor(cpu.r[2]));
                bool set = false;
                {
                    HostCall out(*this);
                    set = aGroundIsSet((void*)receiver, sel_name, value, guestLinkedSdkTold());
                }
                if (set) {
                    ++messages_;
                    returnToGuest(interpreter, 0);
                    result.handled = true;
                    return result;
                }
            }
        }
#endif
        // An image over a buffer of the guest's given to a layer, an image
        // view or a UIImage: the screen shows what the buffer holds as the
        // turn is committed. See CgBridge::imageIsShown.
        if (!stret && cpu.r[2] &&
            (strcmp(sel_name, "setContents:") == 0 || strcmp(sel_name, "setImage:") == 0 ||
             strncmp(sel_name, "imageWithCGImage:", 17) == 0 ||
             strncmp(sel_name, "initWithCGImage:", 16) == 0)) {
            const void* given = objectFor(cpu.r[2]);
            if (given && isNativeObject(given)) {
                static Class ui_image = objc_getClass("UIImage");
                if (ui_image && classDescendsFrom(nativeClassOf(given), ui_image))
                    given = ((const void* (*)(id, SEL))objc_msgSend)((id)given, sel_registerName("CGImage"));
                if (given && CFGetTypeID(given) == CGImageGetTypeID())
                    CgBridge::imageIsShown(*this, const_cast<void*>(given));
            }
        }
        if (!stret && strcmp(sel_name, "searchForServicesOfType:inDomain:") == 0 && receiver &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSNetServiceBrowser"))) {
            if (const char* type = frameworkUTF8((id)objectFor(cpu.r[2]))) {
                sayUnlistedBonjourType("-[NSNetServiceBrowser searchForServicesOfType:inDomain:]",
                                       "browses for", type);
                // Where the send reaches Foundation's own method, such a
                // search begins and finds nobody, as the guest's iOS said.
                Class own = objc_getClass("NSNetServiceBrowser");
                Class from = super ? start_class : (Class)const_cast<void*>(receiverNativeClass());
                if (bonjourSearchFindsNobody(type) &&
                    class_getMethodImplementation(from, sel) == class_getMethodImplementation(own, sel)) {
                    {
                        HostCall out(*this);
                        beginSearchForNobody((void*)receiver);
                    }
                    ++messages_;
                    returnToGuest(interpreter, 0);
                    result.handled = true;
                    return result;
                }
                noteGuestBonjourUse("-[NSNetServiceBrowser searchForServicesOfType:inDomain:]", type,
                                    true);
            }
        }
        if (!stret && strcmp(sel_name, "stop") == 0 && receiver &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSNetServiceBrowser"))) {
            Class own = objc_getClass("NSNetServiceBrowser");
            Class from = super ? start_class : (Class)const_cast<void*>(receiverNativeClass());
            if (class_getMethodImplementation(from, sel) == class_getMethodImplementation(own, sel) &&
                endSearchForNobody((void*)receiver)) {
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
        // And the ones that go on the network by a type named earlier, which
        // is when the system puts up its local network prompt the first time
        // (noteGuestBonjourUse): a session made available -- GKSession.h's
        // "Toggle availability on the network", where a server starts to
        // advertise and a client to browse -- a service published or
        // resolved, and MultipeerConnectivity's advertiser, browser and
        // advertiser assistant started, which advertise and browse for
        // "_<service type>._tcp" (its browser's controller browses once it is
        // shown, and opens the window where it is made, as one that only may
        // ask). The type is asked of the framework's own methods, never of a
        // class of the guest's below them.
        if (!stret && strcmp(sel_name, "setAvailable:") == 0 && receiver && cpu.r[2] &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("GKSession"))) {
            Class gk = objc_getClass("GKSession");
            IMP session_id = gk ? class_getMethodImplementation(gk, @selector(sessionID)) : nullptr;
            id sid = session_id ? ((id (*)(id, SEL))session_id)((id)receiver, @selector(sessionID)) : nil;
            const char* text = frameworkUTF8(sid);
            if (text && *text)
                noteGuestBonjourUse("-[GKSession setAvailable:]", gkSessionServiceType(text), true);
        }
        if (!stret &&
            (strcmp(sel_name, "publish") == 0 || strcmp(sel_name, "publishWithOptions:") == 0) &&
            receiver && classDescendsFrom(receiverNativeClass(), objc_getClass("NSNetService"))) {
            Class ns = objc_getClass("NSNetService");
            IMP type_of = ns ? class_getMethodImplementation(ns, @selector(type)) : nullptr;
            id type = type_of ? ((id (*)(id, SEL))type_of)((id)receiver, @selector(type)) : nil;
            if (const char* text = frameworkUTF8(type))
                noteGuestBonjourUse(sel_name[7] ? "-[NSNetService publishWithOptions:]"
                                                : "-[NSNetService publish]",
                                    text, true);
        }
        if (!stret &&
            (strcmp(sel_name, "resolve") == 0 || strcmp(sel_name, "resolveWithTimeout:") == 0) &&
            receiver && classDescendsFrom(receiverNativeClass(), objc_getClass("NSNetService"))) {
            Class ns = objc_getClass("NSNetService");
            IMP type_of = ns ? class_getMethodImplementation(ns, @selector(type)) : nullptr;
            id type = type_of ? ((id (*)(id, SEL))type_of)((id)receiver, @selector(type)) : nil;
            if (const char* text = frameworkUTF8(type))
                noteGuestBonjourUse(sel_name[7] ? "-[NSNetService resolveWithTimeout:]"
                                                : "-[NSNetService resolve]",
                                    text, false);
        }
        if (!stret &&
            (strcmp(sel_name, "startAdvertisingPeer") == 0 ||
             strcmp(sel_name, "startBrowsingForPeers") == 0 || strcmp(sel_name, "start") == 0 ||
             strcmp(sel_name, "initWithServiceType:session:") == 0 ||
             strcmp(sel_name, "initWithBrowser:session:") == 0) &&
            receiver) {
            static const struct {
                const char* selector;
                const char* cls;      // the receiver's
                const char* by;       // for the line
                const char* type_of;  // the class whose -serviceType names the type
                int from;             // 0 the receiver, 1 the string in r2, 2 the browser in r2
                bool asks;
            } kMultipeer[] = {
                {"startAdvertisingPeer", "MCNearbyServiceAdvertiser",
                 "-[MCNearbyServiceAdvertiser startAdvertisingPeer]", "MCNearbyServiceAdvertiser", 0, true},
                {"startBrowsingForPeers", "MCNearbyServiceBrowser",
                 "-[MCNearbyServiceBrowser startBrowsingForPeers]", "MCNearbyServiceBrowser", 0, true},
                {"start", "MCAdvertiserAssistant", "-[MCAdvertiserAssistant start]",
                 "MCAdvertiserAssistant", 0, true},
                {"initWithServiceType:session:", "MCBrowserViewController",
                 "-[MCBrowserViewController initWithServiceType:session:]", nullptr, 1, false},
                {"initWithBrowser:session:", "MCBrowserViewController",
                 "-[MCBrowserViewController initWithBrowser:session:]", "MCNearbyServiceBrowser", 2, false},
            };
            for (const auto& mc : kMultipeer) {
                if (strcmp(sel_name, mc.selector) != 0) continue;
                if (!classDescendsFrom(receiverNativeClass(), objc_getClass(mc.cls))) break;
                id named = mc.from == 0 ? (id)receiver : mc.from == 1 ? nil : (id)objectFor(cpu.r[2]);
                id service = mc.from == 1 ? (id)objectFor(cpu.r[2]) : nil;
                if (mc.type_of && named &&
                    classDescendsFrom((const void*)object_getClass(named), objc_getClass(mc.type_of))) {
                    IMP type_of = class_getMethodImplementation(objc_getClass(mc.type_of),
                                                                @selector(serviceType));
                    service = type_of ? ((id (*)(id, SEL))type_of)(named, @selector(serviceType)) : nil;
                }
                if (const char* text = frameworkUTF8(service))
                    noteGuestBonjourUse(mc.by, std::string("_") + text + "._tcp", mc.asks);
                break;
            }
        }

#if TARGET_OS_IPHONE
        // -[UIApplication applicationState] while a resign is held from the
        // guest for a system prompt its iOS never showed (system_prompts.mm):
        // Active, which is what its iOS, with no prompt up, would have said,
        // and not the Inactive the launcher is in behind the prompt. Once the
        // hold is over -- answered, or the launcher gone to the background and
        // the held resign told -- the send goes on as it came. Only where it
        // reaches UIKit's own method.
        if (!stret && strcmp(sel_name, "applicationState") == 0 && receiver && appEventResignHeld() &&
            classDescendsFrom(receiverNativeClass(), [UIApplication class])) {
            bool guests = false;
            for (Class c = super ? start_class : (Class)const_cast<void*>(receiverNativeClass());
                 c && !guests; c = class_getSuperclass(c))
                guests = guest_imps_.count({(const void*)c, (const void*)sel}) != 0;
            if (!guests) {
                static std::atomic<bool> said{false};
                if (!said.exchange(true)) {
                    NSLog(@"ios32: the guest asked -[UIApplication applicationState] with a resign "
                          @"held from it: answered UIApplicationStateActive, as its iOS with no "
                          @"prompt up would have");
                }
                ++messages_;
                returnToGuest(interpreter, 0);  // UIApplicationStateActive
                result.handled = true;
                return result;
            }
        }
#endif

        // -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:],
        // which answers only for a group the process is entitled to -- the
        // guest was, and the launcher is entitled to none, so the answer was
        // nil and a store kept there had no URL. A guest that opens its Core
        // Data store in its group container raised "Cannot create an SQL
        // store with a nil URL" out of a -viewDidLoad. The
        // group gets a directory of its own in the guest's container instead,
        // made on first asking: Library/AppGroup/<identifier>, which goes
        // wherever the rest of the guest's data goes. A standalone app's
        // signature has the groups the app was shipped with, and the system
        // answers for those: the directory is the group's, and what the maker's
        // other apps on the device put there is in it.
        if (embedded_ && !super && !stret && !guest_home_.empty() &&
            strcmp(sel_name, "containerURLForSecurityApplicationGroupIdentifier:") == 0 &&
            [(id)receiver isKindOfClass:[NSFileManager class]]) {
            NSString* group = (NSString*)objectFor(cpu.r[2]);
            const bool named =
                group && messageable(group) && [group isKindOfClass:[NSString class]];
            NSURL* answer = named ? systemsGroupDirectory(group) : nil;
            if (!answer && named && group.length &&
                [group rangeOfString:@"/"].location == NSNotFound &&
                ![group hasPrefix:@"."]) {
                NSString* dir = [[@(guest_home_.c_str())
                    stringByAppendingPathComponent:@"Library/AppGroup"]
                    stringByAppendingPathComponent:group];
                if ([[NSFileManager defaultManager] createDirectoryAtPath:dir
                                              withIntermediateDirectories:YES
                                                               attributes:nil
                                                                    error:nil]) {
                    answer = [NSURL fileURLWithPath:dir isDirectory:YES];
                }
            }
            ++messages_;
            returnToGuest(interpreter, answer ? handleFor((void*)answer) : 0);
            result.handled = true;
            return result;
        }

#if TARGET_OS_IPHONE
        // The one UIDeviceOrientationDidChangeNotification a device posts once
        // it has worked out which way up it is, after an app asks for them.
        // Nothing here generates them -- see the -[UIDevice orientation]
        // answer below -- so an app that waits for the first one waits for
        // ever. A game may show its window from its handler, in a
        // dispatch_once, and without one draws into a window that is
        // never on screen. Posted once a session, after the first of the two
        // calls that say the guest is listening, and only while the session it
        // was asked for is still running: at the end of the launch for a guest
        // that listens by then, which is ahead of its first frame, and a
        // moment after the call for any other. See
        // tellTheOrientationTheLaunchAskedFor. The send itself goes on as it
        // would have.
        // +[NSManagedObjectModel mergedModelFromBundles:nil], which means the
        // main bundle -- the launcher's, here, which has no model at all. The
        // guest's own bundle is the one it meant: a guest that merged nothing
        // asked for its entity, got nil, and its launch ended on "A fetch
        // request must have an entity". Answered here with that bundle named.
        if (embedded_ && !super && !stret && guestBundle() && cpu.r[2] == 0 &&
            (strcmp(sel_name, "mergedModelFromBundles:") == 0 ||
             strcmp(sel_name, "mergedModelFromBundles:forStoreMetadata:") == 0) &&
            receiver == (id)objc_getClass("NSManagedObjectModel")) {
            NSArray* bundles = @[(NSBundle*)guest_bundle_];
            id model = nil;
            @try {
                // By message, because this file does not link Core Data: the
                // class is only ever the guest's to have asked for.
                const bool with_metadata = strcmp(sel_name, "mergedModelFromBundles:") != 0;
                model = with_metadata
                            ? ((id (*)(id, SEL, id, id))objc_msgSend)(
                                  receiver, sel_registerName(sel_name), bundles,
                                  (id)objectFor(cpu.r[3]))
                            : ((id (*)(id, SEL, id))objc_msgSend)(
                                  receiver, sel_registerName(sel_name), bundles);
            } @catch (NSException* e) {
                NSLog(@"ios32: merging the guest's models raised %@", ios32::exceptionForTheLog(e));
            }
            ++messages_;
            returnToGuest(interpreter, model ? handleFor((void*)model) : 0);
            result.handled = true;
            return result;
        }
        // NSPersistentContainer by name, which finds its model the way
        // mergedModelFromBundles:nil does -- in the main bundle, the
        // launcher's here -- and answers nil without one. A guest's
        // container came back nil, its viewContext with it, and its first
        // NSFetchedResultsController raised on the nil context. The model is
        // looked for in the guest's own bundle instead and handed over by
        // -initWithName:managedObjectModel:; a name the guest's bundle has no
        // model for goes on as it would have, and fails as it would have.
        if (embedded_ && !super && !stret && guestBundle() &&
            (strcmp(sel_name, "initWithName:") == 0 ||
             strcmp(sel_name, "persistentContainerWithName:") == 0)) {
            static Class const container = objc_getClass("NSPersistentContainer");
            const bool by_class = sel_name[0] == 'p';
            forgetReceiverClass();
            const bool fits = container &&
                              (by_class ? (class_isMetaClass(object_getClass((id)receiver)) &&
                                           [(Class)receiver isSubclassOfClass:container])
                                        : [(id)receiver isKindOfClass:container]);
            NSString* name = fits ? (NSString*)objectFor(cpu.r[2]) : nil;
            NSURL* url = nil;
            if (name && messageable(name) && [name isKindOfClass:[NSString class]]) {
                NSBundle* b = (NSBundle*)guest_bundle_;
                url = [b URLForResource:name withExtension:@"momd"]
                          ?: [b URLForResource:name withExtension:@"mom"];
            }
            static Class const model_class = objc_getClass("NSManagedObjectModel");
            id model = url && model_class
                           ? [((id (*)(id, SEL, NSURL*))objc_msgSend)(
                                 [(id)model_class alloc], @selector(initWithContentsOfURL:), url)
                                 autorelease]
                           : nil;
            if (model) {
                SEL with_model = sel_registerName("initWithName:managedObjectModel:");
                id target = by_class ? [(Class)receiver alloc] : (id)receiver;
                id made = ((id (*)(id, SEL, id, id))objc_msgSend)(target, with_model, name, model);
                if (by_class) [(id)made autorelease];  // +persistentContainerWithName: is +0
                ++messages_;
                returnToGuest(interpreter, made ? handleFor((void*)made) : 0);
                result.handled = true;
                return result;
            }
        }
        // Counted, for -[UIDevice orientation] below. The send goes on.
        //
        // A begin after every begin was ended moves the orientation the guest
        // is answered from Unknown back to the one it is shown in, and on a
        // device that is a change of orientation like any other: the
        // accelerometer starts, its first reading differs from Unknown, and
        // UIDeviceOrientationDidChangeNotification is posted. So it is posted
        // again here (once a session is otherwise all it is). A guest's
        // camera can end them in its -dealloc when the app resigns active,
        // and its new camera ask the orientation before it begins them again:
        // told Unknown, its picture came up the other way up after the
        // notification centre had been pulled down, and its observer, which
        // asks again when it is told the orientation changed, was never told.
        bool begun_again = false;
        if (embedded_ && !super &&
            (strcmp(sel_name, "beginGeneratingDeviceOrientationNotifications") == 0 ||
             strcmp(sel_name, "endGeneratingDeviceOrientationNotifications") == 0)) {
            if (sel_name[0] == 'b') {
                begun_again = device_orientation_ended_;
                ++device_orientation_begun_;
                device_orientation_ended_ = false;
            } else if (device_orientation_begun_ > 0 && --device_orientation_begun_ == 0) {
                device_orientation_ended_ = true;
            }
        }
        // And whether it observes the device's turns at all, which the log
        // says of a guest that turns its own world at a turn of the device
        // after the launch. See listensToTheDevice.
        if (embedded_ && !super && !stret && !device_orientation_observed_ &&
            strcmp(sel_name, "addObserver:selector:name:object:") == 0 && cpu.sp() &&
            memory_.isMapped(cpu.sp()) &&
            [(id)objectFor(memory_.read<uint32_t>(cpu.sp()))
                isEqual:UIDeviceOrientationDidChangeNotification]) {
            device_orientation_observed_ = true;
        }
        if (embedded_ && !super && !stret && (!device_orientation_posted_ || begun_again) &&
            (strcmp(sel_name, "beginGeneratingDeviceOrientationNotifications") == 0 ||
             (strcmp(sel_name, "addObserver:selector:name:object:") == 0 && cpu.sp() &&
              memory_.isMapped(cpu.sp()) &&
              [(id)objectFor(memory_.read<uint32_t>(cpu.sp()))
                  isEqual:UIDeviceOrientationDidChangeNotification]))) {
            device_orientation_posted_ = true;
            device_orientation_owed_ = true;
            ObjCBridge* self_bridge = this;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                if (self_bridge->shut_down_) return;
                self_bridge->payOwedOrientation();
            });
        }
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "setStatusBarOrientation:") == 0 ||
             strcmp(sel_name, "setStatusBarOrientation:animated:") == 0)) {
            const int says = static_cast<int>(cpu.r[2]);
            if (aSetOfTheBarDoesNothing(says, guestLinkedSdkTold(), orientationTheGuestStartedIn())) {
                static std::atomic<uint32_t> said{0};
                if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
                    NSLog(@"ios32: the guest set the status bar to orientation %d; it was started in %d, "
                          @"and from iOS 6 that call did nothing",
                          says, orientationTheGuestStartedIn());
                }
            } else {
                noteGuestOrientation(says);
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
#endif

#if TARGET_OS_IPHONE
        // Game Center's sign-in, refused the way the address book and the
        // music library are. Asked to authenticate, GameKit hands the guest's
        // handler a sign-in screen to present -- the system's own, for an
        // Apple Account -- and the launcher is not something a person should
        // be signing in to Game Center through for a game of 2011. A guest
        // that presented it ended inside UIKit's presentation. So the handler
        // is told what a phone told it when the person said no to the sign-in
        // it showed: no screen, and GKErrorCancelled. That is the answer every
        // guest of the era was written for, because the person could always
        // say no -- and after three refusals GameKit gave it straight away,
        // with no sheet at all.
        //
        // GKErrorNotAuthenticated was the answer here before, and it is not
        // what authenticate ever said: it is what a score report or a
        // leaderboard load says when nobody has signed in. A guest may go on
        // quietly on a cancel and, on anything else, put up a prompt whose only
        // button asks again and gets the same answer.
        //
        // A standalone app is not asked for: it is the app Game Center knows,
        // and the sign-in is that app's to show.
        if (!super && !stret && !processIsTheGuest() &&
            (strcmp(sel_name, "setAuthenticateHandler:") == 0 ||
             strcmp(sel_name, "authenticateWithCompletionHandler:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("GKLocalPlayer"))) {
            // Told later, on the main queue, as a round trip to Game Center
            // was, and never before the call has returned. A guest may ask,
            // then set down that it is waiting, and go on when the handler
            // takes that away: answered inside the call, it waited for an
            // answer it had already had, on its loading screen for good.
            const uint32_t block = cpu.r[2];
            const uint32_t invoke = block ? blockInvokeOf(block) : 0;
            bool held = false;
            const uint32_t kept = invoke ? retainGuestBlock(block, false, &held) : 0;
            // And, for the iOS 4 call, what GameKit then did whatever the
            // outcome: posted GKPlayerAuthenticationDidChangeNotificationName
            // once the attempt was over. A game of that era may hand the call
            // an empty block and wait for the notification instead --
            // its loading scene goes on only once its observer
            // has set the player, "" for nobody -- and without it the
            // splash stayed up for good. Posted inside the call it
            // arrived before the game's first scene was running, which that
            // observer takes for a player change mid-game.
            const bool ios4_call = sel_name[0] == 'a';
            ObjCBridge* self_bridge = this;
            const uint64_t session = serial_;
            id player = receiver;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                if (self_bridge->shut_down_) return;
                if (invoke) {
                    constexpr NSInteger kGKErrorCancelled = 2;
                    NSError* why = [NSError errorWithDomain:@"GKErrorDomain"
                                                       code:kGKErrorCancelled
                                                   userInfo:nil];
                    std::vector<uint32_t> args{kept};
                    if (!ios4_call) args.push_back(0);  // the screen, which is none
                    args.push_back(self_bridge->handleFor((void*)why));
                    std::string failed;
                    self_bridge->callGuestPointer(invoke, args, {}, nullptr, &failed);
                    if (held) ObjCBridge::releaseGuestBlockLaterIn(self_bridge, session, kept);
                }
                if (!ios4_call) return;
                NSString* const* name = (NSString* const*)dlsym(
                    RTLD_DEFAULT, "GKPlayerAuthenticationDidChangeNotificationName");
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:name && *name
                                             ? *name
                                             : @"GKPlayerAuthenticationDidChangeNotificationName"
                                  object:player];
            });
            static bool said = false;
            if (block && !said) {
                said = true;
                NSLog(@"ios32: the guest asked Game Center to sign in (%s); it is "
                      @"told the person declined (GKErrorCancelled), and shown no "
                      @"sign-in screen",
                      sel_name);
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        // CloudKit's container, which is made only for an app entitled to it:
        // +[CKContainer containerWithIdentifier:] and +defaultContainer check
        // the entitlement and trap when it is missing, and the launcher holds
        // none of a guest's iCloud containers. A guest that asks for one
        // at launch, once its embedded frameworks load, took the
        // launcher down in CloudKit. Answered with no container -- the guest
        // is a phone without iCloud -- which a send to it then turns into
        // nothing at all.
        if (!super && !stret && object_isClass(receiver) &&
            (strcmp(sel_name, "defaultContainer") == 0 ||
             strcmp(sel_name, "containerWithIdentifier:") == 0) &&
            objc_getClass("CKContainer") &&
            [(Class)receiver isSubclassOfClass:objc_getClass("CKContainer")]) {
            static bool said = false;
            if (!said) {
                said = true;
                NSLog(@"ios32: the guest asked CloudKit for a container (%s); it is "
                      @"given none, as a phone without iCloud", sel_name);
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }

        // And nil before there is one, never the launcher's own. A guest may
        // name no delegate class; its main nib makes the delegate and
        // connects it last, and a view controller in that nib asks
        // [[UIApplication sharedApplication] delegate] from -viewDidLoad
        // before then. On a phone that is nil and the message to it does
        // nothing; here it was SwiftUI's AppDelegate, which raised on
        // the guest's selector and took the view's setup with it.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "delegate") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            returnToGuest(interpreter, launched_delegate_ ? handleFor(launched_delegate_) : 0u);
            result.handled = true;
            return result;
        }
        // A container made with null callbacks holds the guest's own words,
        // and -makeObjectsPerformSelector: on one is the host messaging each
        // as if it were a host object: 0x40005af0 went to objc_msgSend as an
        // address and the launcher died there. A maps SDK keeps the observers
        // of its map view in such a set and pokes them all at once. Each word
        // is turned into the object it names here and sent to on its own, in
        // the set's order.
        if (!super && !stret && holdsPlainPointers((const void*)receiver) &&
            (strcmp(sel_name, "makeObjectsPerformSelector:") == 0 ||
             strcmp(sel_name, "makeObjectsPerformSelector:withObject:") == 0)) {
            const bool with = strcmp(sel_name, "makeObjectsPerformSelector:withObject:") == 0;
            const std::string name = guestString(cpu.r[2]);
            SEL each = name.empty() ? nullptr : sel_registerName(name.c_str());
            id arg = with ? (id)objectFor(cpu.r[3]) : nil;
            std::vector<const void*> words;
            CFTypeRef cf = (CFTypeRef)receiver;
            if (CFGetTypeID(cf) == CFSetGetTypeID()) {
                words.resize(static_cast<size_t>(CFSetGetCount((CFSetRef)cf)));
                if (!words.empty()) CFSetGetValues((CFSetRef)cf, words.data());
            } else if (CFGetTypeID(cf) == CFArrayGetTypeID()) {
                const CFIndex n = CFArrayGetCount((CFArrayRef)cf);
                words.resize(static_cast<size_t>(n));
                if (n) CFArrayGetValues((CFArrayRef)cf, CFRangeMake(0, n), words.data());
            }
            std::vector<id> objs;
            for (const void* w : words) {
                const uint32_t g = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(w));
                id obj = each ? (id)objectFor(g) : nil;
                if (obj && messageable((const void*)obj)) objs.push_back(obj);
            }
            {
                // Framework code from here, which may call back into the
                // guest on this thread or another; see HostCall.
                HostCall out(*this);
                for (id obj : objs) {
                    if (with) ((void (*)(id, SEL, id))objc_msgSend)(obj, each, arg);
                    else ((void (*)(id, SEL))objc_msgSend)(obj, each);
                }
            }
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        // A table's data source is the object the guest gave it. Today's
        // UITableView can answer -dataSource with a stand-in of UIKit's own in
        // front of that object, and a guest of this era asks for the data
        // source to send it its own methods: a cell that sends its table's a
        // selector of the app's own stops there as an unknown selector. What
        // the guest gives is noted on the table as it gives it, by address
        // alone, and what the table answers is looked behind where it is not
        // that and not the guest's own object; see Ios32DataSourceBehind.
        if (!super && !stret && strcmp(sel_name, "setDataSource:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UITableView"))) {
            objc_setAssociatedObject((id)receiver, &kIos32GuestDataSource, (id)objectFor(cpu.r[2]),
                                     OBJC_ASSOCIATION_ASSIGN);
        }
        if (!super && !stret && strcmp(sel_name, "dataSource") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UITableView"))) {
            id given = ((id (*)(id, SEL))objc_msgSend)(receiver, @selector(dataSource));
            bool guests = false;
            for (Class c = given ? object_getClass(given) : Nil; c && !guests; c = class_getSuperclass(c))
                guests = isSynthesisedClass((const void*)c);
            id behind = guests ? given
                               : Ios32DataSourceBehind(
                                     given, (id)receiver,
                                     objc_getAssociatedObject((id)receiver, &kIos32GuestDataSource),
                                     ^BOOL(id o) { return messageable((const void*)o); });
            if (behind != given) {
                static uint32_t said = 0;
                if (++said <= 3) {
                    NSLog(@"ios32: -[UITableView dataSource] answered %s; the guest is given the "
                          @"%s behind it",
                          object_getClassName(given), object_getClassName(behind));
                }
                given = behind;
            }
            ++messages_;
            returnToGuest(interpreter, given ? handleFor((void*)given) : 0u);
            result.handled = true;
            return result;
        }
        // A Core Animation transaction the guest opens or closes on the main
        // thread, counted so that one it leaves open can be closed for it at
        // the end of its callback (see closeGuestTransactions), and its own
        // late commit for one closed that way answered here: passed on, it
        // would close a transaction the guest never opened -- UIKit's, or the
        // run loop's. UIKit's, so the phone's only: a host without a screen
        // has no transaction to leave open.
#if TARGET_OS_IPHONE
        if (!super && !stret && pthread_main_np() && object_isClass(receiver) &&
            (strcmp(sel_name, "begin") == 0 || strcmp(sel_name, "commit") == 0) &&
            [(Class)receiver isSubclassOfClass:[CATransaction class]]) {
            if (sel_name[0] == 'b') {
                ++guest_transactions_;
            } else if (guest_transactions_ > 0) {
                --guest_transactions_;
            } else if (guest_transactions_closed_ > 0) {
                --guest_transactions_closed_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
#endif
        // And the application's own way out, which is the launcher's: what a
        // guest's application does not answer goes on to the launcher's, and
        // -terminateWithSuccess there ends the process. A guest that gives
        // UIApplication an -exit of its own sends it when its GL view cannot be
        // drawn, and the launcher vanishes with it. A guest asking to quit is a
        // guest that has quit: the session ends, as exit() ends it, and the
        // launcher stays.
        if (embedded_ && !super && !stret &&
            (strcmp(sel_name, "terminateWithSuccess") == 0 ||
             strcmp(sel_name, "_terminateWithStatus:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            NSLog(@"ios32: the guest asked the application to -%s; the guest's session "
                  @"ends, not the launcher",
                  sel_name);
            ios32::noteGuestExited(0);
            result.error = std::string("the guest asked the application to ") + sel_name;
            return result;
        }
        // And the other half: a delegate the guest sets is the guest's, and
        // never the launcher's application's. A guest's own UIApplication
        // subclass may make its delegate in -init and set it on itself; what
        // its class does not implement goes on to the launcher's application,
        // and so did this -- SwiftUI's own UIApplication was handed the guest's
        // delegate, and the launch then found none.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name, "setDelegate:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {
            id given = (id)objectFor(cpu.r[2]);
            if (given != (id)launched_delegate_) {
                [given retain];
                if (launched_delegate_) [(id)launched_delegate_ release];
                launched_delegate_ = (void*)given;
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
#endif
