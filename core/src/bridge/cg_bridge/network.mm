// Part of core/src/bridge/cg_bridge.mm: CgBridge::network()'s chain: SCDynamicStore, CFStream, CFHTTPMessage, CFHost, CFNetService and sockets.
    // The dynamic store itself, which no iOS header declares and an app of
    // the era reached through dlopen and dlsym all the same, to watch
    // State:/Network/Global/IPv4. Answered as a store that could not be opened,
    // because what is in it here is the Mac's own network -- its interfaces and
    // addresses -- which is nothing a guest is told. Every call that takes a
    // store then has none to take, and answers the way the framework does for a
    // null one.
    if (sym == "_SCDynamicStoreCreate" || sym == "_SCDynamicStoreCreateWithOptions" ||
        sym == "_SCDynamicStoreCopyValue" || sym == "_SCDynamicStoreCopyMultiple" ||
        sym == "_SCDynamicStoreCopyKeyList" ||
        sym == "_SCDynamicStoreCreateRunLoopSource" ||
        sym == "_SCDynamicStoreSetNotificationKeys" ||
        sym == "_SCDynamicStoreSetDispatchQueue") {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: the guest asked for the dynamic store; there is none for it");
        }
        return answer(0);  // NULL, or FALSE
    }

    // A stream that was made is a stream, and is answered as one.
    //
    // Everything below refuses on behalf of a stream that was never made --
    // the HTTP request stream and the CFHost pair answer null -- but streams
    // do get made: CFReadStreamCreateWithBytesNoCopy and ...WithFile, the
    // socket pairs and the bound pair are all generated, and they hand back
    // real ones. The refusals took those too, by name, so a file read through
    // a stream failed to open and a socket's read side never said a byte had
    // arrived while its write side, generated, wrote. So the stream argument
    // decides: one this side gave out is operated on, and only the null that a
    // refused create left behind is refused.
    GuestMemory& memory = interpreter.memoryRef();
    // Only something this side handed out can be a stream: objectFor answers
    // any mapped guest address with a host pointer into the guest window, and
    // asking that for its type ID reads the guest's bytes as a CFType.
    //
    // And what it hands out is validated before CFGetTypeID reads its header.
    // A value in handle range can name a slot whose object is gone, and the
    // blocks below asked that of the first argument of every call that fell
    // through to them: a guest could die in CFGetTypeID at launch.
    auto realOf = [&](uint32_t g, CFTypeID want) -> CFTypeRef {
        bool an_object = false;
        // Through tokenFor whatever the word looks like: an object can reach
        // the guest as a shell in its heap rather than as a handle -- see
        // guestShellFor -- and tokenFor checks a shell as carefully as it
        // checks a handle. Asked of handles alone, a file stream that is a
        // shell is taken as null and every CFReadStreamOpen of a resource
        // refused.
        void* o = objc.tokenFor(g, &an_object);
        if (!o || !an_object) return nullptr;
        if (!objc.nativeObject(o)) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 4)
                NSLog(@"ios32: %s: handle 0x%x names no live object (%p); taken as null",
                      sym.c_str(), g, o);
            return nullptr;
        }
        if (CFGetTypeID((CFTypeRef)o) == want) return (CFTypeRef)o;
        // An object that is no stream of CoreFoundation's and answers as one
        // is a stream to it: it sends NSInputStream's messages to whatever is
        // not its own. An HTTP library of the era handed its request's body
        // over in a plain NSObject around an input stream, to count the bytes
        // as they went, and taken as null here every POST of it failed with
        // "Unable to create read stream".
        const bool answers =
            (want == CFReadStreamGetTypeID() &&
             [(id)o respondsToSelector:@selector(read:maxLength:)]) ||
            (want == CFWriteStreamGetTypeID() &&
             [(id)o respondsToSelector:@selector(write:maxLength:)]);
        return answers ? (CFTypeRef)o : nullptr;
    };
    const bool stream_op =
        sym == "_CFReadStreamOpen" || sym == "_CFReadStreamClose" ||
        sym == "_CFReadStreamGetStatus" || sym == "_CFReadStreamHasBytesAvailable" ||
        sym == "_CFReadStreamRead" || sym == "_CFReadStreamCopyError" ||
        sym == "_CFReadStreamCopyProperty" || sym == "_CFReadStreamSetProperty" ||
        sym == "_CFReadStreamScheduleWithRunLoop" || sym == "_CFReadStreamUnscheduleFromRunLoop";
    auto give = [&](CFTypeRef o) { return answer(o ? objc.handleFor((void*)o) : 0); };
    // Where the framework call itself is made, for everything below that is a
    // stream's, a socket's, a host's or a net service's: outside the bridge's
    // section, by the rule the generator has for the same families -- OUTSIDE
    // in tools/generate_bridges.py, and gen::detail::callOutside for why. These
    // share locks with threads the framework runs for itself, and those
    // threads call framework methods a guest may have replaced while they
    // hold one: a close made holding the section waited, taking the socket
    // off its run loop, for the lock the socket manager's thread held, and
    // that thread waited in enterBridge.
    //
    // `waiting` lends the turn as well, and is how a call handed an object
    // that already exists is made: it may wait for that object's lock, and
    // some wait for the network besides. `outside` keeps the turn, for a call
    // that makes an object and has nothing yet to wait for. Either runs the
    // framework call and nothing else: every word of the guest's is read and
    // every token resolved before it, into locals -- another thread may run
    // guest code meanwhile -- and what is written back is bounded after it.
    // A message and an authentication are data and no thread's but the
    // caller's, and are made inside as they were.
    auto waiting = [&](auto&& call) -> decltype(auto) {
        return callOutsideTheBridge(objc, true, call);
    };
    auto outside = [&](auto&& call) -> decltype(auto) {
        return callOutsideTheBridge(objc, false, call);
    };
    // The read side's, which are all refused below by name; of the write
    // side's only the client is, the rest being generated and real already.
    if (auto rs = stream_op ? (CFReadStreamRef)realOf(cpu.r[0], CFReadStreamGetTypeID())
                            : nullptr) {
        if (sym == "_CFReadStreamOpen")
            return answer(waiting([&] { return CFReadStreamOpen(rs); }));
        if (sym == "_CFReadStreamClose") {
            waiting([&] { CFReadStreamClose(rs); });
            return answer(0);
        }
        if (sym == "_CFReadStreamGetStatus")
            return answer(static_cast<uint32_t>(
                waiting([&] { return CFReadStreamGetStatus(rs); })));
        if (sym == "_CFReadStreamHasBytesAvailable")
            return answer(waiting([&] { return CFReadStreamHasBytesAvailable(rs); }));
        if (sym == "_CFReadStreamRead") {
            const uint32_t buf = cpu.r[1], len = cpu.r[2];
            if (len && memory.regionEnd(buf) < static_cast<uint64_t>(buf) + len)
                return answer(static_cast<uint32_t>(-1));
            // Waits for the stream to open and for a byte to arrive, and what
            // it waits for may be a thread that has to get into the guest
            // first. Asking whether there are bytes first, to keep the turn
            // for a read that has some, would be asking for the same lock
            // with the section held.
            UInt8* const into = memory.host(buf);
            const CFIndex got = waiting([&] { return CFReadStreamRead(rs, into, len); });
            return answer(static_cast<uint32_t>(got));
        }
        if (sym == "_CFReadStreamCopyError")
            return give(waiting([&] { return CFReadStreamCopyError(rs); }));
        if (sym == "_CFReadStreamCopyProperty" || sym == "_CFReadStreamSetProperty") {
            auto key = (CFStringRef)(cpu.r[1] ? objc.objectFor(cpu.r[1]) : nullptr);
            if (sym == "_CFReadStreamCopyProperty")
                return give(key ? waiting([&] { return CFReadStreamCopyProperty(rs, key); })
                                : nullptr);
            auto value = (CFTypeRef)(cpu.r[2] ? objc.objectFor(cpu.r[2]) : nullptr);
            return answer(key && waiting([&] { return CFReadStreamSetProperty(rs, key, value); }));
        }
        if (sym == "_CFReadStreamScheduleWithRunLoop" ||
            sym == "_CFReadStreamUnscheduleFromRunLoop") {
            auto loop = (CFRunLoopRef)(cpu.r[1] ? objc.objectFor(cpu.r[1]) : nullptr);
            auto mode = (CFStringRef)(cpu.r[2] ? objc.objectFor(cpu.r[2]) : nullptr);
            if (loop && mode) {
                const bool on = sym == "_CFReadStreamScheduleWithRunLoop";
                waiting([&] {
                    if (on) CFReadStreamScheduleWithRunLoop(rs, loop, mode);
                    else CFReadStreamUnscheduleFromRunLoop(rs, loop, mode);
                });
            }
            return answer(0);
        }
    }
    // (stream, events, callback, context): the callback is guest code, so
    // CoreFoundation is handed a record of this side's as the info, the way a
    // run-loop source's is, with the guest's retain and release for
    // CoreFoundation to call on the info: when the client is set, around each
    // delivery, and when it is replaced, taken away or goes with the stream
    // (see guest_info_hold.h). A null callback takes the client away.
    if (sym == "_CFReadStreamSetClient" || sym == "_CFWriteStreamSetClient") {
        const bool reading = sym == "_CFReadStreamSetClient";
        CFTypeRef s = realOf(cpu.r[0], reading ? CFReadStreamGetTypeID() : CFWriteStreamGetTypeID());
        if (s) {
            const CFOptionFlags events = cpu.r[1];
            const uint32_t fn = cpu.r[2], ctx = cpu.r[3];
            CFStreamClientContext host{0, nullptr, nullptr, nullptr, nullptr};
            if (fn) {
                const GuestCFContext words = guestCFContextAt(memory, ctx);
                stream_clients_.push_back({&objc, fn, words.info, {}});
                StreamClient* rec = &stream_clients_.back();
                rec->hold.take(words);
                host.info = rec;
                if (rec->hold.retain) host.retain = &retainGuestInfoMutable<StreamClient>;
                if (rec->hold.release) host.release = &releaseGuestInfoMutable<StreamClient>;
            }
            const Boolean ok = waiting([&]() -> Boolean {
                return reading
                           ? CFReadStreamSetClient(
                                 (CFReadStreamRef)s, events,
                                 fn ? [](CFReadStreamRef st, CFStreamEventType t, void* i) {
                                     StreamClient::deliver(st, t, i);
                                 } : nullptr,
                                 fn ? &host : nullptr)
                           : CFWriteStreamSetClient(
                                 (CFWriteStreamRef)s, events,
                                 fn ? [](CFWriteStreamRef st, CFStreamEventType t, void* i) {
                                     StreamClient::deliver(st, t, i);
                                 } : nullptr,
                                 fn ? &host : nullptr);
            });
            return answer(ok);
        }
    }

    // ---- CFHTTPMessage, CFHTTPAuthentication and CFHost, when there is one
    //
    // The same rule as the streams': a call handed real objects is made, and
    // a call handed the null a refused create left behind falls through to
    // the refusal below. A message is a data structure -- a server in an app
    // parses requests and builds responses with it and never opens a stream
    // -- and a name resolves through the host's resolver. An HTTP stream over
    // a real message is the host's own CFNetwork, whose read side is answered
    // above.
    //
    // A CFStreamError is two words here, the domain and the error, and twice
    // that on the host.
    auto obj = [&](uint32_t g, CFTypeID want) { return realOf(g, want); };
    auto any = [&](uint32_t g) -> CFTypeRef {
        bool an_object = false;
        void* o = objc.tokenFor(g, &an_object);  // a shell as well; see realOf
        return o && an_object ? (CFTypeRef)o : nullptr;
    };
    auto putError = [&](uint32_t at, const CFStreamError& e) {
        if (at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + 8) {
            memory.write<uint32_t>(at, static_cast<uint32_t>(e.domain));
            memory.write<uint32_t>(at + 4, static_cast<uint32_t>(e.error));
        }
    };
    auto putBool = [&](uint32_t at, Boolean b) {
        if (at && memory.regionEnd(at) > at) memory.write<uint8_t>(at, b ? 1 : 0);
    };
    const CFTypeID kMsg = CFHTTPMessageGetTypeID(), kHost = CFHostGetTypeID(),
                   kAuth = CFHTTPAuthenticationGetTypeID(), kStr = CFStringGetTypeID(),
                   kURL = CFURLGetTypeID(), kData = CFDataGetTypeID();
    auto msgAt = [&](int i) { return (CFHTTPMessageRef)obj(cpu.r[i], kMsg); };
    // network() is asked about every name CgBridge::call has not answered by
    // then, so the blocks below that read their first argument as an object
    // only do it for a name that could be theirs: _CFHTTPMessage...,
    // _CFHTTPAuthentication... and _CFHost... here, _CFNetService... further
    // down. Without that every AUGraph call -- an opaque pointer in the handle
    // table, not a CFType -- had CFGetTypeID asked of its graph five times
    // over. A character test and not a prefix compare, because
    // tools/census.py reads a compare as a claim.
    const std::string& name = sym.str();
    const bool cfh = name.size() > 4 && name[1] == 'C' && name[2] == 'F' && name[3] == 'H';
    // And _CFNetService... for the two blocks further down that do the same.
    const bool cfn = name.size() > 4 && name[1] == 'C' && name[2] == 'F' && name[3] == 'N';
    auto strAt = [&](int i) { return (CFStringRef)obj(cpu.r[i], kStr); };
    // A host's, a net service's, a browser's or a monitor's client: the
    // record, with a cell of guest memory the CFStreamError is handed over
    // in, and the context CoreFoundation is given for it -- the record as the
    // info, and the guest's retain and release for CoreFoundation to call on
    // it when the client is set or the object made, and when it is replaced,
    // taken away or invalidated (see guest_info_hold.h). CFHostClientContext
    // and CFNetServiceClientContext are the same five words.
    auto hostClient = [&](uint32_t fn, uint32_t ctx, auto* context) {
        const GuestCFContext words = guestCFContextAt(memory, ctx);
        host_clients_.push_back({&objc, fn, words.info, objc.allocGuest(8), {}});
        HostClient* rec = &host_clients_.back();
        rec->hold.take(words);
        *context = {0, rec, rec->hold.retain ? &retainGuestInfo<HostClient> : nullptr,
                    rec->hold.release ? &releaseGuestInfo<HostClient> : nullptr, nullptr};
    };
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (sym == "_CFHTTPMessageGetTypeID") return answer(static_cast<uint32_t>(kMsg));
    // CFNetDiagnostics, which iOS 11 deprecated and still exports: a
    // diagnostic over a URL, and the passive status check, which looks at the
    // interfaces and sends nothing. An app asks it before a request; the
    // description comes back as an object the guest releases.
    if (sym == "_CFNetDiagnosticCreateWithURL" && obj(cpu.r[1], kURL))
        return give(CFNetDiagnosticCreateWithURL(nullptr, (CFURLRef)obj(cpu.r[1], kURL)));
    if (sym == "_CFNetDiagnosticCopyNetworkStatusPassively") {
        auto diag = (CFNetDiagnosticRef)any(cpu.r[0]);
        const uint32_t desc_at = cpu.r[1];
        CFStringRef desc = nullptr;
        const CFNetDiagnosticStatus st =
            diag ? CFNetDiagnosticCopyNetworkStatusPassively(diag, desc_at ? &desc : nullptr)
                 : kCFNetDiagnosticErr;
        if (desc_at && memory.regionEnd(desc_at) >= static_cast<uint64_t>(desc_at) + 4)
            memory.write<uint32_t>(desc_at, desc ? objc.handleFor((void*)desc) : 0);
        return answer(static_cast<uint32_t>(st));
    }
    if (sym == "_CFHTTPMessageCreateEmpty")
        return give(CFHTTPMessageCreateEmpty(nullptr, cpu.r[1] != 0));
    if (sym == "_CFHTTPMessageCreateRequest" && strAt(1) && obj(cpu.r[2], kURL) && strAt(3))
        return give(CFHTTPMessageCreateRequest(nullptr, strAt(1), (CFURLRef)obj(cpu.r[2], kURL),
                                               strAt(3)));
    if (sym == "_CFHTTPMessageCreateResponse" && strAt(3))
        return give(CFHTTPMessageCreateResponse(nullptr, static_cast<int32_t>(cpu.r[1]),
                                                cpu.r[2] ? strAt(2) : nullptr, strAt(3)));
    if (sym == "_CFHTTPMessageCreateCopy" && msgAt(1))
        return give(CFHTTPMessageCreateCopy(nullptr, msgAt(1)));
    if (CFHTTPMessageRef m = cfh ? msgAt(0) : nullptr) {
        if (sym == "_CFHTTPMessageIsRequest") return answer(CFHTTPMessageIsRequest(m));
        if (sym == "_CFHTTPMessageIsHeaderComplete") return answer(CFHTTPMessageIsHeaderComplete(m));
        if (sym == "_CFHTTPMessageCopyVersion") return give(CFHTTPMessageCopyVersion(m));
        if (sym == "_CFHTTPMessageCopyBody") return give(CFHTTPMessageCopyBody(m));
        if (sym == "_CFHTTPMessageCopyAllHeaderFields") return give(CFHTTPMessageCopyAllHeaderFields(m));
        if (sym == "_CFHTTPMessageCopySerializedMessage")
            return give(CFHTTPMessageCopySerializedMessage(m));
        if (sym == "_CFHTTPMessageCopyRequestURL") return give(CFHTTPMessageCopyRequestURL(m));
        if (sym == "_CFHTTPMessageCopyRequestMethod") return give(CFHTTPMessageCopyRequestMethod(m));
        if (sym == "_CFHTTPMessageCopyResponseStatusLine")
            return give(CFHTTPMessageCopyResponseStatusLine(m));
        if (sym == "_CFHTTPMessageGetResponseStatusCode")
            return answer(static_cast<uint32_t>(CFHTTPMessageGetResponseStatusCode(m)));
        if (sym == "_CFHTTPMessageCopyHeaderFieldValue")
            return give(strAt(1) ? CFHTTPMessageCopyHeaderFieldValue(m, strAt(1)) : nullptr);
        if (sym == "_CFHTTPMessageSetHeaderFieldValue") {
            if (strAt(1)) CFHTTPMessageSetHeaderFieldValue(m, strAt(1), cpu.r[2] ? strAt(2) : nullptr);
            return answer(0);
        }
        if (sym == "_CFHTTPMessageSetBody") {
            if (auto d = (CFDataRef)obj(cpu.r[1], kData)) CFHTTPMessageSetBody(m, d);
            return answer(0);
        }
        if (sym == "_CFHTTPMessageAppendBytes") {
            const uint32_t p = cpu.r[1], n = cpu.r[2];
            if (n && memory.regionEnd(p) < static_cast<uint64_t>(p) + n) return answer(0);
            return answer(CFHTTPMessageAppendBytes(m, n ? memory.host(p) : nullptr, n));
        }
        // (request, failure response, user, password, scheme, for proxy): the
        // last two on the stack.
        if (sym == "_CFHTTPMessageAddAuthentication") {
            const uint32_t scheme = memory.read<uint32_t>(cpu.sp());
            const Boolean proxy = memory.read<uint32_t>(cpu.sp() + 4) != 0;
            return answer(CFHTTPMessageAddAuthentication(
                m, msgAt(1), cpu.r[2] ? strAt(2) : nullptr, cpu.r[3] ? strAt(3) : nullptr,
                scheme ? (CFStringRef)obj(scheme, kStr) : nullptr, proxy));
        }
        // (request, authentication, credentials, &error)
        if (sym == "_CFHTTPMessageApplyCredentialDictionary") {
            auto auth = (CFHTTPAuthenticationRef)obj(cpu.r[1], kAuth);
            auto dict = (CFDictionaryRef)any(cpu.r[2]);
            CFStreamError e{};
            const Boolean ok = auth && dict && CFHTTPMessageApplyCredentialDictionary(m, auth, dict, &e);
            putError(cpu.r[3], e);
            return answer(ok);
        }
    }
    if (sym == "_CFHTTPAuthenticationCreateFromResponse" && msgAt(1))
        return give(CFHTTPAuthenticationCreateFromResponse(nullptr, msgAt(1)));
    if (auto auth = cfh ? (CFHTTPAuthenticationRef)obj(cpu.r[0], kAuth) : nullptr) {
        if (sym == "_CFHTTPAuthenticationIsValid") {
            CFStreamError e{};
            const Boolean ok = CFHTTPAuthenticationIsValid(auth, &e);
            putError(cpu.r[1], e);
            return answer(ok);
        }
        if (sym == "_CFHTTPAuthenticationCopyMethod") return give(CFHTTPAuthenticationCopyMethod(auth));
        if (sym == "_CFHTTPAuthenticationCopyRealm") return give(CFHTTPAuthenticationCopyRealm(auth));
        if (sym == "_CFHTTPAuthenticationCopyDomains") return give(CFHTTPAuthenticationCopyDomains(auth));
        if (sym == "_CFHTTPAuthenticationRequiresAccountDomain")
            return answer(CFHTTPAuthenticationRequiresAccountDomain(auth));
        if (sym == "_CFHTTPAuthenticationRequiresUserNameAndPassword")
            return answer(CFHTTPAuthenticationRequiresUserNameAndPassword(auth));
        if (sym == "_CFHTTPAuthenticationRequiresOrderedRequests")
            return answer(CFHTTPAuthenticationRequiresOrderedRequests(auth));
        if (sym == "_CFHTTPAuthenticationAppliesToRequest")
            return answer(msgAt(1) && CFHTTPAuthenticationAppliesToRequest(auth, msgAt(1)));
    }
    if (sym == "_CFReadStreamCreateForHTTPRequest" && msgAt(1)) {
        CFHTTPMessageRef request = msgAt(1);
        return give(outside([&] { return CFReadStreamCreateForHTTPRequest(nullptr, request); }));
    }
    if (sym == "_CFReadStreamCreateForStreamedHTTPRequest" && msgAt(1) &&
        obj(cpu.r[2], CFReadStreamGetTypeID())) {
        CFHTTPMessageRef request = msgAt(1);
        auto body = (CFReadStreamRef)obj(cpu.r[2], CFReadStreamGetTypeID());
        return give(outside(
            [&] { return CFReadStreamCreateForStreamedHTTPRequest(nullptr, request, body); }));
    }

    // A host: by name, by address, or a copy.
    if (sym == "_CFHostCreateWithName" && strAt(1)) {
        CFStringRef named = strAt(1);
        return give(outside([&] { return CFHostCreateWithName(nullptr, named); }));
    }
    if (sym == "_CFHostCreateWithAddress" && obj(cpu.r[1], kData)) {
        auto address = (CFDataRef)obj(cpu.r[1], kData);
        return give(outside([&] { return CFHostCreateWithAddress(nullptr, address); }));
    }
    if (sym == "_CFHostCreateCopy" && obj(cpu.r[1], kHost)) {
        auto original = (CFHostRef)obj(cpu.r[1], kHost);
        return give(outside([&] { return CFHostCreateCopy(nullptr, original); }));
    }
    if (auto host = cfh ? (CFHostRef)obj(cpu.r[0], kHost) : nullptr) {
        // Synchronous when there is no client, as on a device: the caller has
        // asked to wait for the resolver.
        if (sym == "_CFHostStartInfoResolution") {
            CFStreamError e{};
            // The resolver's answer is waited for where there is no client.
            const auto info = static_cast<CFHostInfoType>(cpu.r[1]);
            const uint32_t error_at = cpu.r[2];
            const Boolean ok =
                waiting([&] { return CFHostStartInfoResolution(host, info, &e); });
            putError(error_at, e);
            return answer(ok);
        }
        if (sym == "_CFHostCancelInfoResolution") {
            const auto info = static_cast<CFHostInfoType>(cpu.r[1]);
            waiting([&] { CFHostCancelInfoResolution(host, info); });
            return answer(0);
        }
        // Get, not Copy: the host keeps these, and so does the handle table.
        if (sym == "_CFHostGetAddressing" || sym == "_CFHostGetNames" ||
            sym == "_CFHostGetReachability") {
            Boolean resolved = false;
            const bool addressing = sym == "_CFHostGetAddressing", names = sym == "_CFHostGetNames";
            const uint32_t resolved_at = cpu.r[1];
            CFTypeRef got = waiting([&]() -> CFTypeRef {
                return addressing ? (CFTypeRef)CFHostGetAddressing(host, &resolved)
                       : names    ? (CFTypeRef)CFHostGetNames(host, &resolved)
                                  : (CFTypeRef)CFHostGetReachability(host, &resolved);
            });
            putBool(resolved_at, resolved);
            return give(got);
        }
        if (sym == "_CFHostScheduleWithRunLoop" || sym == "_CFHostUnscheduleFromRunLoop") {
            auto loop = (CFRunLoopRef)any(cpu.r[1]);
            auto mode = (CFStringRef)obj(cpu.r[2], kStr);
            if (loop && mode) {
                const bool on = sym == "_CFHostScheduleWithRunLoop";
                waiting([&] {
                    if (on) CFHostScheduleWithRunLoop(host, loop, mode);
                    else CFHostUnscheduleFromRunLoop(host, loop, mode);
                });
            }
            return answer(0);
        }
        // (host, callback, context): callback(host, info type, &error, info),
        // the error handed to the guest in a cell of the record's own.
        if (sym == "_CFHostSetClient") {
            const uint32_t fn = cpu.r[1], ctx = cpu.r[2];
            if (!fn) return answer(waiting([&] { return CFHostSetClient(host, nullptr, nullptr); }));
            CFHostClientContext host_ctx;
            hostClient(fn, ctx, &host_ctx);
            return answer(waiting([&] { return CFHostSetClient(
                host,
                [](CFHostRef h, CFHostInfoType type, const CFStreamError* e, void* i) {
                    auto* c = static_cast<HostClient*>(i);
                    c->deliver("CFHost client", e,
                               {c->bridge->handleFor((void*)h), static_cast<uint32_t>(type)});
                },
                &host_ctx); }));
        }
    } else if (cfh && (sym == "_CFHostStartInfoResolution" ||
                       sym == "_CFHostCancelInfoResolution" ||
                       sym == "_CFHostGetAddressing" || sym == "_CFHostGetNames" ||
                       sym == "_CFHostGetReachability" ||
                       sym == "_CFHostScheduleWithRunLoop" ||
                       sym == "_CFHostUnscheduleFromRunLoop" ||
                       sym == "_CFHostSetClient")) {
        // A host that is not one -- null, most often, because the name it was
        // made from was. CFNetwork crashes on that; a guest of this era wrote
        // the check after the call instead, so the answer that keeps its
        // thread going is the one a resolution that failed gives: false, no
        // addresses, and nothing resolved. Unanswered, it is "no bridge", and
        // the guest's thread stops at its reachability check.
        if (sym == "_CFHostStartInfoResolution") putError(cpu.r[2], CFStreamError{});
        if (sym == "_CFHostGetAddressing" || sym == "_CFHostGetNames" ||
            sym == "_CFHostGetReachability")
            putBool(cpu.r[1], false);
        return answer(0);
    }
    // A stream pair to a host that was made: the two out-parameters are the
    // fourth and fifth arguments, r3 and the first stack word.
    if (sym == "_CFStreamCreatePairWithSocketToCFHost" && obj(cpu.r[1], kHost)) {
        CFReadStreamRef r = nullptr;
        CFWriteStreamRef w = nullptr;
        auto to = (CFHostRef)obj(cpu.r[1], kHost);
        const auto port = static_cast<SInt32>(cpu.r[2]);
        const uint32_t read_at = cpu.r[3], write_at = memory.read<uint32_t>(cpu.sp());
        outside([&] { CFStreamCreatePairWithSocketToCFHost(nullptr, to, port, &r, &w); });
        auto put = [&](uint32_t at, CFTypeRef o) {
            if (at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4)
                memory.write<uint32_t>(at, o ? objc.handleFor((void*)o) : 0);
        };
        put(read_at, r);
        put(write_at, w);
        return answer(0);
    }
#pragma clang diagnostic pop

    // Nothing is created, and nothing is copied out of what was not created.
    // Null is a value every one of these callers already reads: a message, a
    // stream, an authentication scheme, a header dictionary and a stream
    // property are all things a real exchange can fail to produce.
    if (sym == "_CFHTTPMessageCreateRequest" ||
        sym == "_CFReadStreamCreateForHTTPRequest" ||
        sym == "_CFReadStreamCreateForStreamedHTTPRequest" ||
        sym == "_CFHTTPAuthenticationCreateFromResponse" ||
        sym == "_CFHTTPMessageCopyAllHeaderFields" ||
        sym == "_CFHTTPMessageCopyResponseStatusLine" ||
        sym == "_CFHTTPAuthenticationCopyMethod" ||
        sym == "_CFHTTPAuthenticationCopyRealm" ||
        sym == "_CFReadStreamCopyProperty" ||
        // The rest of the message half, which builds a request rather than
        // sending one -- and is here for the same reason as the rest: an app
        // that builds a message means to put it on a socket, and there is no
        // socket layer underneath. Answering the build and refusing the send
        // would leave the guest holding a complete request and no way to be
        // told what happened to it, which is the shape this whole block
        // exists to avoid. A guest's own HTTP client is what asks.
        sym == "_CFHTTPMessageCreateEmpty" ||
        sym == "_CFHTTPMessageCopyVersion" ||
        sym == "_CFHTTPMessageCopyHeaderFieldValue" ||
        sym == "_CFHTTPMessageCopySerializedMessage" ||
        // The socket half of the same argument, which nothing here had to
        // make until an app arrived that does not use CFNetwork's HTTP at
        // all. Google Analytics' -[GANTCPSocket connect:port:] -- the caller
        // this and the pair-maker below were written for -- resolves a name and
        // then writes its own request onto the socket. Null is what a name that
        // resolves to nothing gives back, and this side has no resolver to give
        // it anything else.
        sym == "_CFHostCreateWithName" ||
        // FTP, which CFNetwork stopped carrying: a stream that cannot be made
        // is null, and both spellings say so to a caller that checks.
        sym == "_CFReadStreamCreateWithFTPURL" ||
        sym == "_CFWriteStreamCreateWithFTPURL") {
        return answer(0);
    }

    // The pair-maker answers nothing in r0 and everything through two
    // out-parameters, so the refusal has to be written where the caller will
    // go looking for it. CFSocketStream.h states the contract this follows:
    // a failure during creation sets both stream references to NULL. A caller
    // that passed stack slots rather than zeroed ivars would otherwise read
    // whatever was in them and hand two invented handles back to the shims
    // below, which would answer about them as though they were streams.
    if (sym == "_CFStreamCreatePairWithSocketToCFHost") {
        GuestMemory& memory = interpreter.memoryRef();
        // Allocator, host and port in r0-r2; the two the guest is waiting on
        // are the fourth and fifth arguments, so r3 and the first stack word.
        auto clear = [&](uint32_t p) {
            if (p && memory.regionEnd(p) >= static_cast<uint64_t>(p) + 4)
                memory.write<uint32_t>(p, 0);
        };
        clear(cpu.r[3]);
        clear(memory.read<uint32_t>(cpu.sp()));
        return answer(0);
    }

    // Configuring, tearing down, and asking yes or no about the stream that
    // was never made. False throughout: no header was recorded, no property
    // accepted, no client registered, no run loop watching, nothing opened and
    // nothing holding bytes. The four that return void are here too, because
    // nothing reads r0 on the way back from those.
    if (sym == "_CFHTTPMessageSetHeaderFieldValue" ||
        sym == "_CFReadStreamSetProperty" || sym == "_CFReadStreamSetClient" ||
        // The write twin of that one. The generator refuses both for the same
        // reason -- a CFWriteStreamClientCallBack is a function pointer, which
        // it will not marshal -- and only the read one was ever picked up
        // here, because every app before this had its request written for it
        // by CFNetwork and only read the answer back.
        sym == "_CFWriteStreamSetClient" ||
        sym == "_CFReadStreamScheduleWithRunLoop" ||
        sym == "_CFReadStreamUnscheduleFromRunLoop" ||
        sym == "_CFReadStreamOpen" || sym == "_CFReadStreamClose" ||
        sym == "_CFReadStreamHasBytesAvailable" ||
        sym == "_CFHTTPMessageIsHeaderComplete" ||
        sym == "_CFHTTPMessageApplyCredentialDictionary" ||
        sym == "_CFHTTPAuthenticationIsValid" ||
        sym == "_CFHTTPAuthenticationRequiresAccountDomain" ||
        sym == "_CFHTTPAuthenticationRequiresUserNameAndPassword" ||
        // Appending to the message that was never made, which is how a
        // response is fed in byte by byte.
        sym == "_CFHTTPMessageAppendBytes" ||
        // And the rest of what can be asked of a message that is not there:
        // the real calls above answer only for one that is. A guest that builds
        // a request with CFHTTPMessageCreateRequest and is given null sets its
        // body on the null, and without these stops at "no bridge for
        // _CFHTTPMessageSetBody".
        sym == "_CFHTTPMessageSetBody" || sym == "_CFHTTPMessageCopyBody" ||
        sym == "_CFHTTPMessageCopyRequestURL" ||
        sym == "_CFHTTPMessageCopyRequestMethod" ||
        sym == "_CFHTTPMessageIsRequest" || sym == "_CFHTTPMessageCreateCopy" ||
        sym == "_CFHTTPMessageCreateResponse" ||
        sym == "_CFHTTPMessageAddAuthentication") {
        return answer(0);
    }

    // No status code rather than an invented one. Any plausible number here is
    // a claim that a server answered, and a caller that believes it goes on to
    // treat whatever it has as the body.
    if (sym == "_CFHTTPMessageGetResponseStatusCode") return answer(0);

    // The one answer that must not be zero. Zero is kCFStreamStatusNotOpen,
    // which reads as "has not started yet": a caller polling for progress sits
    // on that forever, which is the wait this whole group exists to prevent
    // rather than a variant of it.
    if (sym == "_CFReadStreamGetStatus") return answer(kCFStreamStatusError);

    // Negative rather than zero, because zero from a read is end of stream --
    // and a caller told that believes it holds a complete body, so a refused
    // download would come back as a truncated asset bundle instead of an error.
    if (sym == "_CFReadStreamRead") return answer(static_cast<uint32_t>(-1));

    // A real error, because the status above says there is one and the caller
    // that was told so is exactly the caller that asks what happened. CFError's
    // accessors do not take null -- CFErrorGetCode on it faults inside
    // CoreFoundation, several frames below anything that could name the
    // culprit. Cannot-connect rather than no-internet: the reachability shim
    // further down this file reports the network as up, and two shims
    // contradicting each other is how an app ends up waiting for a link that
    // is already there to come back. It is also terminal for the host asked
    // about, so a caller retries at most once.
    //
    // Made +1: Copy means the caller owns it, and the handle table's own
    // reference is not the guest's to release.
    if (sym == "_CFReadStreamCopyError") {
        NSError* e = [[NSError alloc]
            initWithDomain:NSURLErrorDomain
                      code:NSURLErrorCannotConnectToHost
                  userInfo:@{NSLocalizedDescriptionKey: @"Could not connect to the server."}];
        return answer(objc.handleFor((void*)e));
    }

    // Proxies, answered as a device with none configured answers them: a
    // settings dictionary that says the HTTP, the HTTPS and the automatic
    // one are all off, and for any URL a list of one entry whose type is
    // none -- "connect directly", which is what CFNetwork works out from
    // such settings (and from an empty dictionary) whatever the URL. Both
    // are made here from constants: the Mac's own settings, or a
    // simulator's, which are the Mac's, are nothing a guest is told, so
    // neither question is passed on.
    //
    // Null was the answer once, on the reasoning that nothing is configured.
    // But null from CFNetworkCopyProxiesForURL is not "no proxy", it is "the
    // question failed", and an HTTP library many apps of the era carry asks
    // it before every request and ends the request there with an error of
    // its own ("Unable to obtain information on proxy servers needed for
    // request") before a byte is sent. IOS32_PROXY_ANSWER=0 answers null
    // again.
    //
    // Made +1: Copy means the caller owns it, as with the error above.
    if (sym == "_CFNetworkCopySystemProxySettings" || sym == "_CFNetworkCopyProxiesForURL") {
        static const bool refused = [] {
            const char* v = getenv("IOS32_PROXY_ANSWER");
            return v && v[0] == '0';
        }();
        if (refused) return answer(0);
        if (sym == "_CFNetworkCopySystemProxySettings") {
            // kCFNetworkProxiesHTTPSEnable is declared for the Mac alone;
            // the word in the dictionary is the same on both.
            NSDictionary* off = [[NSDictionary alloc] initWithObjectsAndKeys:
                @0, (NSString*)kCFNetworkProxiesHTTPEnable,
                @0, @"HTTPSEnable",
                @0, (NSString*)kCFNetworkProxiesProxyAutoConfigEnable, nil];
            return answer(objc.handleFor((void*)off));
        }
        // Nothing autoreleased: whose pool is innermost here is the guest's
        // business.
        NSDictionary* none = [[NSDictionary alloc] initWithObjectsAndKeys:
            (NSString*)kCFProxyTypeNone, (NSString*)kCFProxyTypeKey, nil];
        NSArray* direct = [[NSArray alloc] initWithObjects:none, nil];
        [none release];
        return answer(objc.handleFor((void*)direct));
    }
    // The one that takes a script would have to run it to say anything at
    // all, and a script that was fetched is the thing that cannot happen.
    if (sym == "_CFNetworkCopyProxiesForAutoConfigurationScript") return answer(0);
    // ---- CFNetService and its browser: Bonjour, on the host's own
    //
    // A service and a browser are real objects, handed out as handles; their
    // client callbacks are guest code, given a record of this side's as the
    // info, entered from the run loop the guest scheduled them on, with a
    // cell of guest memory the CFStreamError is handed over in -- CFHost's
    // arrangement. A CFStreamError is two words here.
    auto netError = [&](uint32_t at, const CFStreamError& e) { putError(at, e); };
    const CFTypeID kService = CFNetServiceGetTypeID(), kBrowser = CFNetServiceBrowserGetTypeID();
    auto serviceAt = [&](int i) { return (CFNetServiceRef)obj(cpu.r[i], kService); };
    auto browserAt = [&](int i) { return (CFNetServiceBrowserRef)obj(cpu.r[i], kBrowser); };
    auto loopAndMode = [&](CFRunLoopRef* loop, CFStringRef* mode) {
        *loop = (CFRunLoopRef)any(cpu.r[1]);
        *mode = (CFStringRef)any(cpu.r[2]);
        return *loop && *mode;
    };
    if (sym == "_CFNetServiceCreate") {
        auto domain = strAt(1), type = strAt(2), name = strAt(3);
        const SInt32 port = static_cast<SInt32>(memory.read<uint32_t>(cpu.sp()));
        return give(domain && type && name
                        ? outside([&] { return CFNetServiceCreate(nullptr, domain, type, name, port); })
                        : nullptr);
    }
    // The copy, the TXT record both ways, and a stream pair to a resolved
    // service: (alloc, service, &read, &write), the out-parameters in r2 and
    // r3. Five or six apps' Bonjour each.
    if (sym == "_CFNetServiceCreateCopy" && serviceAt(1)) {
        CFNetServiceRef original = serviceAt(1);
        return give(outside([&] { return CFNetServiceCreateCopy(nullptr, original); }));
    }
    if (sym == "_CFNetServiceCreateDictionaryWithTXTData" && obj(cpu.r[1], kData)) {
        auto txt = (CFDataRef)obj(cpu.r[1], kData);
        return give(outside([&] { return CFNetServiceCreateDictionaryWithTXTData(nullptr, txt); }));
    }
    if (sym == "_CFNetServiceCreateTXTDataWithDictionary") {
        auto dict = (CFDictionaryRef)obj(cpu.r[1], CFDictionaryGetTypeID());
        return give(dict ? outside([&] { return CFNetServiceCreateTXTDataWithDictionary(nullptr, dict); })
                         : nullptr);
    }
    if (sym == "_CFStreamCreatePairWithSocketToNetService") {
        CFReadStreamRef rs = nullptr;
        CFWriteStreamRef ws = nullptr;
        const uint32_t read_at = cpu.r[2], write_at = cpu.r[3];
        if (CFNetServiceRef svc = serviceAt(1))
            outside([&] { CFStreamCreatePairWithSocketToNetService(nullptr, svc, &rs, &ws); });
        for (auto [at, o] : {std::pair<uint32_t, CFTypeRef>{read_at, rs}, {write_at, ws}}) {
            if (at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4)
                memory.write<uint32_t>(at, o ? objc.handleFor((void*)o) : 0);
        }
        return answer(0);
    }
    if (CFNetServiceRef svc = cfn ? serviceAt(0) : nullptr) {
        if (sym == "_CFNetServiceGetDomain")
            return answer(objc.handleFor((void*)waiting([&] { return CFNetServiceGetDomain(svc); })));
        if (sym == "_CFNetServiceGetType")
            return answer(objc.handleFor((void*)waiting([&] { return CFNetServiceGetType(svc); })));
        if (sym == "_CFNetServiceGetName")
            return answer(objc.handleFor((void*)waiting([&] { return CFNetServiceGetName(svc); })));
        if (sym == "_CFNetServiceGetPortNumber")
            return answer(static_cast<uint32_t>(
                waiting([&] { return CFNetServiceGetPortNumber(svc); })));
        if (sym == "_CFNetServiceGetTargetHost") {
            CFStringRef h = waiting([&] { return CFNetServiceGetTargetHost(svc); });
            return answer(h ? objc.handleFor((void*)h) : 0);
        }
        if (sym == "_CFNetServiceGetAddressing") {
            CFArrayRef addrs = waiting([&] { return CFNetServiceGetAddressing(svc); });
            return answer(addrs ? objc.handleFor((void*)addrs) : 0);
        }
        if (sym == "_CFNetServiceGetTXTData") {
            CFDataRef d = waiting([&] { return CFNetServiceGetTXTData(svc); });
            return answer(d ? objc.handleFor((void*)d) : 0);
        }
        if (sym == "_CFNetServiceSetTXTData") {
            auto txt = (CFDataRef)any(cpu.r[1]);
            return answer(waiting([&] { return CFNetServiceSetTXTData(svc, txt); }));
        }
        if (sym == "_CFNetServiceCancel") {
            waiting([&] { CFNetServiceCancel(svc); });
            return answer(0);
        }
        if (sym == "_CFNetServiceRegisterWithOptions") {
            CFStreamError e{};
            // Synchronous without a client, and so is the resolve below.
            const CFOptionFlags options = cpu.r[1];
            const uint32_t error_at = cpu.r[2];
            CFStringRef type = waiting([&] { return CFNetServiceGetType(svc); });
            if (const char* listed_as = type ? frameworkUTF8((id)type) : nullptr) {
                sayUnlistedBonjourType("CFNetServiceRegisterWithOptions", "advertises", listed_as);
                // And the system's local network prompt, the first time.
                noteGuestBonjourUse("CFNetServiceRegisterWithOptions", listed_as, true);
            }
            const Boolean ok =
                waiting([&] { return CFNetServiceRegisterWithOptions(svc, options, &e); });
            netError(error_at, e);
            return answer(ok);
        }
        if (sym == "_CFNetServiceResolveWithTimeout") {
            // The timeout is a double in r1 and r2; the error pointer in r3.
            const uint64_t bits = (uint64_t(cpu.r[2]) << 32) | cpu.r[1];
            double timeout;
            memcpy(&timeout, &bits, 8);
            CFStreamError e{};
            const uint32_t error_at = cpu.r[3];
            // A resolve, which may put up the system's local network prompt;
            // see noteGuestBonjourUse.
            CFStringRef type = waiting([&] { return CFNetServiceGetType(svc); });
            if (const char* listed_as = type ? frameworkUTF8((id)type) : nullptr)
                noteGuestBonjourUse("CFNetServiceResolveWithTimeout", listed_as, false);
            const Boolean ok =
                waiting([&] { return CFNetServiceResolveWithTimeout(svc, timeout, &e); });
            netError(error_at, e);
            return answer(ok);
        }
        if (sym == "_CFNetServiceScheduleWithRunLoop" || sym == "_CFNetServiceUnscheduleFromRunLoop") {
            CFRunLoopRef loop;
            CFStringRef mode;
            if (loopAndMode(&loop, &mode)) {
                const bool on = sym == "_CFNetServiceScheduleWithRunLoop";
                waiting([&] {
                    if (on) CFNetServiceScheduleWithRunLoop(svc, loop, mode);
                    else CFNetServiceUnscheduleFromRunLoop(svc, loop, mode);
                });
            }
            return answer(0);
        }
        if (sym == "_CFNetServiceSetClient") {
            const uint32_t fn = cpu.r[1], ctx = cpu.r[2];
            if (!fn) return answer(waiting([&] { return CFNetServiceSetClient(svc, nullptr, nullptr); }));
            CFNetServiceClientContext context;
            hostClient(fn, ctx, &context);
            return answer(waiting([&] { return CFNetServiceSetClient(
                svc,
                [](CFNetServiceRef s, CFStreamError* e, void* i) {
                    auto* c = static_cast<HostClient*>(i);
                    c->deliver("CFNetService client", e, {c->bridge->handleFor((void*)s)});
                },
                &context); }));
        }
    }
    if (sym == "_CFNetServiceBrowserCreate") {
        // (allocator, callback, context): the callback is
        // (browser, flags, domain or service, &error, info).
        const uint32_t fn = cpu.r[1], ctx = cpu.r[2];
        if (!fn) return answer(0);
        CFNetServiceClientContext context;
        hostClient(fn, ctx, &context);
        CFNetServiceBrowserRef made = outside([&] { return CFNetServiceBrowserCreate(
            nullptr,
            [](CFNetServiceBrowserRef b, CFOptionFlags flags, CFTypeRef found, CFStreamError* e, void* i) {
                auto* c = static_cast<HostClient*>(i);
                c->deliver("CFNetServiceBrowser client", e,
                           {c->bridge->handleFor((void*)b), static_cast<uint32_t>(flags),
                            found ? c->bridge->handleFor((void*)found) : 0u});
            },
            &context); });
        for (HostClient& c : host_clients_)
            if (c.browser == made) c.browser = nullptr;
        static_cast<HostClient*>(context.info)->browser = made;
        return give(made);
    }
    if (CFNetServiceBrowserRef browser = cfn ? browserAt(0) : nullptr) {
        HostClient* client = nullptr;
        for (HostClient& c : host_clients_)
            if (c.browser == browser) client = &c;
        // One that searches for nobody (below) is at it already for whatever
        // else it is asked to look for.
        const auto busy = [&](uint32_t error_at) {
            netError(error_at, CFStreamError{kCFStreamErrorDomainNetServices, kCFNetServicesErrorInProgress});
            return answer(0);
        };
        if (sym == "_CFNetServiceBrowserSearchForServices") {
            CFStreamError e{};
            CFStringRef domain = strAt(1), type = strAt(2);
            const uint32_t error_at = cpu.r[3];
            // A type the launcher's NSBonjourServices does not list is
            // refused on a device; see bonjour_types.h.
            if (client && client->finds_nobody) return busy(error_at);
            if (const char* listed_as = type ? frameworkUTF8((id)type) : nullptr) {
                sayUnlistedBonjourType("CFNetServiceBrowserSearchForServices", "browses for", listed_as);
                // Which the guest's iOS never did: its search began, and the
                // callback had nothing to say until the search was stopped.
                // (A browser on no run loop searched inside the call until
                // then; that one too is answered at once.)
                if (client && domain && bonjourSearchFindsNobody(listed_as)) {
                    client->finds_nobody = true;
                    netError(error_at, e);
                    return answer(1);
                }
                noteGuestBonjourUse("CFNetServiceBrowserSearchForServices", listed_as, true);
            }
            const Boolean ok =
                domain && type
                    ? waiting([&] { return CFNetServiceBrowserSearchForServices(browser, domain, type, &e); })
                    : false;
            netError(error_at, e);
            return answer(ok);
        }
        // (browser, registrationDomains, &error): the domains come back to
        // the guest's client callback as strings, which the browser's callout
        // above already hands over.
        if (sym == "_CFNetServiceBrowserSearchForDomains") {
            CFStreamError e{};
            const Boolean registration = cpu.r[1] != 0;
            const uint32_t error_at = cpu.r[2];
            if (client && client->finds_nobody) return busy(error_at);
            const Boolean ok = waiting(
                [&] { return CFNetServiceBrowserSearchForDomains(browser, registration, &e); });
            netError(error_at, e);
            return answer(ok);
        }
        if (sym == "_CFNetServiceBrowserStopSearch") {
            // The error is the guest's, handed in to be reported to its own
            // callback; read in its two words.
            CFStreamError e{};
            if (cpu.r[1] && memory.regionEnd(cpu.r[1]) >= static_cast<uint64_t>(cpu.r[1]) + 8)
                e = {static_cast<CFIndex>(memory.read<int32_t>(cpu.r[1])), static_cast<SInt32>(memory.read<int32_t>(cpu.r[1] + 4))};
            CFStreamError* const given = cpu.r[1] ? &e : nullptr;
            if (client && client->finds_nobody) {
                // The callback is told of the stop, with the error handed in,
                // at a later turn of the loop.
                client->finds_nobody = false;
                ObjCBridge* const maker = &objc;
                const uint64_t session = objc.serial();
                CFRunLoopRef const loop = CFRunLoopGetCurrent();
                CFRetain(browser);
                CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
                    ObjCBridge* const now = ObjCBridge::live();
                    if (now == maker && now->serial() == session && client->browser == browser)
                        client->deliver("CFNetServiceBrowser client", &e, {now->handleFor((void*)browser), 0u, 0u});
                    CFRelease(browser);
                });
                CFRunLoopWakeUp(loop);
                return answer(0);
            }
            waiting([&] { CFNetServiceBrowserStopSearch(browser, given); });
            return answer(0);
        }
        if (sym == "_CFNetServiceBrowserInvalidate") {
            if (client) client->finds_nobody = false, client->browser = nullptr;
            waiting([&] { CFNetServiceBrowserInvalidate(browser); });
            return answer(0);
        }
        if (sym == "_CFNetServiceBrowserScheduleWithRunLoop" || sym == "_CFNetServiceBrowserUnscheduleFromRunLoop") {
            CFRunLoopRef loop;
            CFStringRef mode;
            if (loopAndMode(&loop, &mode)) {
                const bool on = sym == "_CFNetServiceBrowserScheduleWithRunLoop";
                waiting([&] {
                    if (on) CFNetServiceBrowserScheduleWithRunLoop(browser, loop, mode);
                    else CFNetServiceBrowserUnscheduleFromRunLoop(browser, loop, mode);
                });
            }
            return answer(0);
        }
    }
    // A monitor of one service's records -- the TXT record, in practice --
    // made the browser's way: (allocator, service, callback, context), the
    // callback (monitor, service, type, rdata, &error, info) with its last two
    // on the stack. A game watches its multiplayer peers with one.
    if (sym == "_CFNetServiceMonitorCreate") {
        CFNetServiceRef svc = serviceAt(1);
        const uint32_t fn = cpu.r[2], ctx = cpu.r[3];
        if (!svc || !fn) return answer(0);
        CFNetServiceClientContext context;
        hostClient(fn, ctx, &context);
        return give(outside([&] { return CFNetServiceMonitorCreate(
            nullptr, svc,
            [](CFNetServiceMonitorRef m, CFNetServiceRef s, CFNetServiceMonitorType type, CFDataRef rdata,
               CFStreamError* e, void* i) {
                auto* c = static_cast<HostClient*>(i);
                c->deliver("CFNetServiceMonitor client", e,
                           {c->bridge->handleFor((void*)m), s ? c->bridge->handleFor((void*)s) : 0u,
                            static_cast<uint32_t>(type), rdata ? c->bridge->handleFor((void*)rdata) : 0u});
            },
            &context); }));
    }
    if (sym == "_CFNetServiceMonitorGetTypeID") return answer(static_cast<uint32_t>(CFNetServiceMonitorGetTypeID()));
    if (auto monitor = cfn ? (CFNetServiceMonitorRef)obj(cpu.r[0], CFNetServiceMonitorGetTypeID()) : nullptr) {
        // A monitor on no run loop starts synchronously: CFNetwork runs a loop
        // of its own until the record changes, which for a peer that is not
        // there is never -- and that wait would be inside the bridge. Such a
        // start is refused with kCFNetServicesErrorInvalid instead; a
        // scheduled one is the asynchronous start every app of this era makes.
        static std::set<const void*> scheduled;
        if (sym == "_CFNetServiceMonitorStart") {
            CFStreamError e{};
            Boolean ok = false;
            const auto record = static_cast<CFNetServiceMonitorType>(cpu.r[1]);
            const uint32_t error_at = cpu.r[2];
            if (scheduled.count((const void*)monitor)) {
                ok = waiting([&] { return CFNetServiceMonitorStart(monitor, record, &e); });
            } else {
                e = {kCFStreamErrorDomainNetServices, kCFNetServicesErrorInvalid};
            }
            netError(error_at, e);
            return answer(ok);
        }
        if (sym == "_CFNetServiceMonitorStop") {
            CFStreamError e{};
            if (cpu.r[1] && memory.regionEnd(cpu.r[1]) >= static_cast<uint64_t>(cpu.r[1]) + 8)
                e = {static_cast<CFIndex>(memory.read<int32_t>(cpu.r[1])), static_cast<SInt32>(memory.read<int32_t>(cpu.r[1] + 4))};
            CFStreamError* const given = cpu.r[1] ? &e : nullptr;
            waiting([&] { CFNetServiceMonitorStop(monitor, given); });
            return answer(0);
        }
        if (sym == "_CFNetServiceMonitorInvalidate") {
            waiting([&] { CFNetServiceMonitorInvalidate(monitor); });
            scheduled.erase((const void*)monitor);
            return answer(0);
        }
        if (sym == "_CFNetServiceMonitorScheduleWithRunLoop" || sym == "_CFNetServiceMonitorUnscheduleFromRunLoop") {
            CFRunLoopRef loop;
            CFStringRef mode;
            if (loopAndMode(&loop, &mode)) {
                if (sym == "_CFNetServiceMonitorScheduleWithRunLoop") {
                    waiting([&] { CFNetServiceMonitorScheduleWithRunLoop(monitor, loop, mode); });
                    scheduled.insert((const void*)monitor);
                } else {
                    waiting([&] { CFNetServiceMonitorUnscheduleFromRunLoop(monitor, loop, mode); });
                    scheduled.erase((const void*)monitor);
                }
            }
            return answer(0);
        }
    }
    // A socket pair to a peer named by a CFSocketSignature: three SInt32s and
    // a CFData, sixteen bytes here and twenty-four on the host. The streams
    // are real ones, answered as the generated socket pairs' are.
    if (sym == "_CFStreamCreatePairWithPeerSocketSignature") {
        const uint32_t sig = cpu.r[1], read_out = cpu.r[2], write_out = cpu.r[3];
        if (!sig || memory.regionEnd(sig) < static_cast<uint64_t>(sig) + 16) return answer(0);
        CFSocketSignature host{static_cast<SInt32>(memory.read<uint32_t>(sig)),
                               static_cast<SInt32>(memory.read<uint32_t>(sig + 4)),
                               static_cast<SInt32>(memory.read<uint32_t>(sig + 8)),
                               (CFDataRef)any(memory.read<uint32_t>(sig + 12))};
        CFReadStreamRef rs = nullptr;
        CFWriteStreamRef ws = nullptr;
        outside([&] {
            CFStreamCreatePairWithPeerSocketSignature(nullptr, &host, read_out ? &rs : nullptr,
                                                      write_out ? &ws : nullptr);
        });
        if (read_out && memory.regionEnd(read_out) >= static_cast<uint64_t>(read_out) + 4)
            memory.write<uint32_t>(read_out, rs ? objc.handleFor((void*)rs) : 0);
        if (write_out && memory.regionEnd(write_out) >= static_cast<uint64_t>(write_out) + 4)
            memory.write<uint32_t>(write_out, ws ? objc.handleFor((void*)ws) : 0);
        return answer(0);
    }
    // The asynchronous form, (script or URL, target, callback, context), which
    // answers with a source the guest adds to its loop and then waits on. It
    // is answered DIRECT, for the reason above -- but answered, through the
    // guest's own callback from its own loop, because a guest that waits for
    // the callback waits for ever on a null source. The context is a
    // CFStreamClientContext, whose retain CFNetwork enters here and whose
    // release when the source comes off its loop (measured on the Mac).
    if (sym == "_CFNetworkExecuteProxyAutoConfigurationURL" ||
        sym == "_CFNetworkExecuteProxyAutoConfigurationScript") {
        const uint32_t fn = cpu.r[2], ctx = cpu.r[3];
        if (!fn) return answer(0);
        const GuestCFContext words = guestCFContextAt(memory, ctx);
        pac_clients_.push_back({&objc, fn, words.info, nullptr, false, {}});
        PacClient* c = &pac_clients_.back();
        c->hold.take(words);
        retainGuestInfoFirst(c);
        CFRunLoopSourceContext context{};
        context.info = c;
        context.schedule = [](void* i, CFRunLoopRef loop, CFStringRef) {
            CFRunLoopSourceSignal(static_cast<CFRunLoopSourceRef>(static_cast<PacClient*>(i)->source));
            CFRunLoopWakeUp(loop);
        };
        context.cancel = [](void* i, CFRunLoopRef, CFStringRef) { PacClient::letGo(i); };
        context.release = [](const void* i) { PacClient::letGo(const_cast<void*>(i)); };
        context.perform = [](void* i) { PacClient::deliver(i); };
        CFRunLoopSourceRef source = CFRunLoopSourceCreate(nullptr, 0, &context);
        c->source = source;
        return answer(source ? objc.handleFor((void*)source) : 0);
    }
