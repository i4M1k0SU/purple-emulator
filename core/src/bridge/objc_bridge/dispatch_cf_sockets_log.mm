// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: more of the Objective-C runtime, CFSocket, CFURL's escapes, CFRunLoopRun and NSLog.
    case 103: {
    if (sym == "_CFUUIDCreateFromUUIDBytes") {
        // Words in the order the guest laid them out, taken through the same
        // walk every other argument list here goes through -- registers first
        // and then the stack -- so the fourth one comes off the stack without
        // this having to know that it does. That walk is Args::next's rule in
        // core/src/bridge/libc_bridge.mm, spelled out because Args is local to that
        // file. Both sides are little-endian ARM, so a word copied as a word
        // puts each byte back where the guest had it.
        uint32_t core = 0, stack_off = 0;
        auto word = [&]() -> uint32_t {
            if (core < 4) return cpu.r[core++];
            uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
            stack_off += 4;
            return v;
        };
        word();  // the allocator, which the guest reads out of the zeroed trap
                 // page and which every caller passes as the default one
        CFUUIDBytes bytes = {};
        auto* into = reinterpret_cast<uint8_t*>(&bytes);
        for (size_t at = 0; at < sizeof bytes; at += 4) {
            const uint32_t w = word();
            memcpy(into + at, &w, 4);
        }
        CFUUIDRef made = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, bytes);
        returnToGuest(interpreter, made ? handleFor((void*)made) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 104
    // CoreFoundation entry points the guest reaches for directly.
    case 104: {
    if (sym == "_CFAbsoluteTimeGetCurrent") {
        double t = CFAbsoluteTimeGetCurrent();
        uint64_t bits;
        memcpy(&bits, &t, 8);
        cpu.r[0] = static_cast<uint32_t>(bits);
        cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        cpu.pc() = cpu.lr() & ~1u;
        r.handled = true;
        return r;
    }
    }  // and on into case 105
    // Percent escaping, forwarded rather than approximated.
    //
    // Both of these are decided by a character set the caller supplies, and
    // the Foundation methods that replaced them take no such set, so reading
    // only the string argument was not a rounding error. -[ASIFormDataRequest
    // encodeURL:] asks for ":/?#[]@!$ &'()*+,;=\"<>%{}|\\^~`" to be escaped so
    // that a form field holding an `&` stays one field, and Facebook's login
    // parameters ask for "?=&+"; the query-allowed set leaves every one of
    // those alone, which posts a different body than the guest wrote. The
    // unescaping side was outright inverted: a null set means leave all the
    // escapes in place, not take them all out.
    //
    // Deprecated since iOS 9 and still exactly what the guest called; saying
    // so on every build helps nobody.
    case 105: {
    if (sym == "_CFURLCreateStringByAddingPercentEscapes" ||
        sym == "_CFURLCreateStringByReplacingPercentEscapesUsingEncoding") {
        CFStringRef str = (CFStringRef)objectFor(cpu.r[1]);
        CFStringRef out = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (str && sym == "_CFURLCreateStringByAddingPercentEscapes") {
            // (allocator, original, leaveUnescaped, legalToEscape, encoding) --
            // five words, so the encoding is the first one on the stack.
            out = CFURLCreateStringByAddingPercentEscapes(
                nullptr, str, (CFStringRef)objectFor(cpu.r[2]),
                (CFStringRef)objectFor(cpu.r[3]), memory_.read<uint32_t>(cpu.sp()));
        } else if (str) {
            out = CFURLCreateStringByReplacingPercentEscapesUsingEncoding(
                nullptr, str, (CFStringRef)objectFor(cpu.r[2]), cpu.r[3]);
        }
#pragma clang diagnostic pop
        returnToGuest(interpreter, handleFor((void*)out));
        r.handled = true;
        return r;
    }
    }  // and on into case 106
    // The encoding the call above wants, in the numbering it wants. A pure
    // mapping, and the instruction before the escaping call in
    // -[ASIFormDataRequest encodeURL:]: unbridged, the encoder died here
    // rather than anywhere that had to do with the network.
    case 106: {
    if (sym == "_CFStringConvertNSStringEncodingToEncoding") {
        returnToGuest(interpreter, CFStringConvertNSStringEncodingToEncoding(cpu.r[0]));
        r.handled = true;
        return r;
    }
    }  // and on into case 107
    // A plist out of bytes. Hand-written because the generator refuses it, and
    // for a reason that is only about the *format* argument: it is an
    // `enum CFPropertyListFormat *` the callee writes through, and nothing in
    // a declaration says how many bytes that is on the guest's side. Here it
    // is one word, which is what an enum is in both processes.
    //
    // A guest can read a whole archive of its data through this
    // one call, so unbridged that is a black screen and nothing else.
    case 107: {
    if (sym == "_CFPropertyListCreateWithData") {
        // (allocator, data, options, format, error) -- five words, so the
        // error pointer is the first one on the stack.
        CFDataRef data = (CFDataRef)objectFor(cpu.r[1]);
        CFPropertyListFormat format = kCFPropertyListBinaryFormat_v1_0;
        CFErrorRef error = nullptr;
        CFPropertyListRef out =
            data ? CFPropertyListCreateWithData(nullptr, data, cpu.r[2], &format,
                                                &error)
                 : nullptr;
        // Both out-parameters are optional and both are written only where the
        // guest really gave an address inside its own memory; see
        // GuestMemory::regionEnd, and every other bridge that writes back.
        const uint32_t fmt_at = cpu.r[3];
        if (fmt_at && memory_.regionEnd(fmt_at) >= static_cast<uint64_t>(fmt_at) + 4)
            memory_.write<uint32_t>(fmt_at, static_cast<uint32_t>(format));
        const uint32_t err_at = memory_.read<uint32_t>(cpu.sp());
        if (error && err_at && memory_.regionEnd(err_at) >= static_cast<uint64_t>(err_at) + 4) {
            memory_.write<uint32_t>(err_at, handleFor((void*)error));
        } else if (error) {
            // Nobody asked for it, and the call created it anyway: this side
            // owns it. Released rather than leaked, because a plist that fails
            // to parse tends to fail again on the next frame.
            CFRelease(error);
        }
        returnToGuest(interpreter, handleFor((void*)out));
        r.handled = true;
        return r;
    }
    }  // and on into case 108
    case 108: {
    // The count -retainCount answers, asked in C: the object's own less this
    // bridge's references and the releases it declined. Hand-written because
    // the generated form answered the real count, with the handle table's two
    // in it, and a 64-bit immortal count cut to its low word. See
    // guestRetainCount.
    if (sym == "_CFGetRetainCount") {
        const uint32_t word = cpu.r[0];
        // Only what the host can count, as CFRelease below; a guest block or
        // a word that names nothing has one reference as far as anyone here
        // can say.
        id obj = (id)objectFor(word);
        if (obj && !messageable(obj)) obj = nil;
        uint32_t count = 1;
        if (obj) {
            const unsigned long real = (unsigned long)CFGetRetainCount((CFTypeRef)obj);
            count = ledgered(word) ? guestRetainCount(word, obj, real)
                    : real >= (1ul << 30) ? UINT32_MAX
                                          : static_cast<uint32_t>(real);
        }
        returnToGuest(interpreter, count);
        r.handled = true;
        return r;
    }
    if (sym == "_CFRelease" || sym == "_ios32_collection_release") {
        // A standard container's callback has it behind an allocator.
        if (sym != "_CFRelease") cpu.r[0] = cpu.r[1];
        // The camera's tokens first. They are guest addresses rather than
        // handles, so objectFor answers with the *cell* -- a host address that
        // is not an object at all -- and releasing it is a fault in
        // objc_release with nothing in the report to say where it came from.
        // This is also where the guest's hold on a frame is let go; see
        // ObjCBridge::cameraTokenRef, and cg_bridge, which answers CFRetain
        // and takes the hold there.
        //
        // And an object Swift counts is let go of by its own method; see
        // swift_counts.mm.
        if (cameraTokenRef(cpu.r[0], false) || countSwiftObject(cpu.r[0], false)) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // Not a shell's: see objc_storeStrong for why the guest's counts
        // never reach a host object it was only ever shown.
        //
        // Off the ledger where the guest had it there -- a CFRelease balances
        // a retain, an +alloc or a CFRetain alike -- and released either way,
        // because what a Create function answered is the guest's without the
        // ledger having heard of it. See guestTookReference.
        //
        // Except a literal, which CFRelease could take the last reference of
        // and a phone never let it: see ledgered.
        if (!shell_objects_.count(cpu.r[0])) {
            // And never what the host cannot count: a guest block at its own
            // address in the window, whose isa is a guest cell (see the
            // CFRetain arm in cg_bridge, and objc_release, which skips the
            // same words).
            id obj = (id)objectFor(cpu.r[0]);
            if (obj && !messageable(obj)) obj = nil;
            if (obj) {
                const bool owed = ledgered(cpu.r[0]) && guestMayRelease(obj);
                if (owed || !ledgered(cpu.r[0])) guestLetGoOfItsLast(obj);
                // Nor one of a kind the ledger is whole for, where nothing
                // owed means the reference is somebody else's; see
                // declinesUnownedRelease.
                const bool declined =
                    !owed && ledgered(cpu.r[0]) &&
                    declinesUnownedRelease(obj, "_CFRelease", cpu.lr() & ~1u);
                const bool released = !declined && (owed || !isImageLiteral(cpu.r[0]));
                // IOS32_CFWATCH: every CFRelease the ledger did not count, with
                // the object, its class, the guest's caller and what became
                // of it. One that is let through takes a reference from
                // whoever else holds the object -- the table's second first --
                // and what it costs shows only at the session's end; see
                // referencesToGiveBack. Here, because this arm is the one a
                // CFRelease reaches: the switch is entered before any bridge
                // is asked, and nothing below it is asked once it answers.
                // The watch used to sit in cg_bridge beside CFRetain, in a
                // half of that arm no call could arrive at, and never printed.
                static const bool cfwatch = getenv("IOS32_CFWATCH") != nullptr;
                if (__builtin_expect(cfwatch, 0) && !owed) {
                    NSLog(@"ios32: cfwatch CFRelease of %p (%s, count %ld) the "
                          @"ledger did not count, from %#x: %s",
                          obj, object_getClassName(obj),
                          (long)CFGetRetainCount((CFTypeRef)obj), cpu.lr() & ~1u,
                          released ? "let through" : declined ? "declined" : "a literal's, kept");
                }
                if (released) [obj release];
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 109
    case 109: {
    if (sym == "_CFRunLoopRunInMode") {
        // (mode, seconds, returnAfterSourceHandled) -- a nested turn of the
        // host's run loop, which is what the guest is asking for and what it
        // got on the device. Unity's display-link callback takes one every
        // frame so that touches land inside the frame rather than after it;
        // refusing the call ended the callback, and a repaint that never
        // returns is a picture that never appears.
        //
        // The interval is the guest's own and always a fraction of a frame,
        // but it is bounded here anyway: this runs inside a guest callback, so
        // whatever it waits for is time the frame does not have. Sources that
        // fire during it re-enter the bridge at depth, which the callback path
        // already supports -- it is how a modal alert has always worked.
        // iOS aligns a 64-bit argument to four rather than eight, so the
        // interval sits in r1:r2 with nothing skipped and the flag follows in
        // r3.
        uint64_t bits = cpu.r[1] | (static_cast<uint64_t>(cpu.r[2]) << 32);
        double secs;
        memcpy(&secs, &bits, 8);
        if (!(secs > 0.0)) secs = 0.0;
        if (secs > 0.01) secs = 0.01;
        NSString* mode = (NSString*)objectFor(cpu.r[0]);
        SInt32 res;
        {
            // And the section comes off for the length of it, which is the
            // whole reason this call is affordable at all.
            //
            // Ten milliseconds is nothing to a frame and it is everything to
            // the rest of the process: the bridge lock serialises every trap
            // any context makes, so a thread parked in mach_msg with it held
            // is not a slow call but a stopped emulator. A guest's analytics
            // thread can do this eighty-six times a second while Unity's preload
            // worker loads the first scene beside it -- `sample` caught that
            // thread inside CFRunLoopRunInMode in 2148 of 2228 samples with
            // every other thread in the process parked in enterBridge, the
            // worker advancing at 45k guest steps a second and the whole
            // process at 6% of one core.
            //
            // A source that fires during the turn re-enters the bridge as an
            // ordinary entry rather than at depth, which is what it is: the
            // host call is what is running, and this thread is inside it. That
            // is the same boundary GuestRun draws around interpretation and
            // HostCall around an ffi_call, and it is drawn here for the same
            // reason -- the lock covers the bridge, not the framework.
            noteNestedMainTurn("CFRunLoopRunInMode", cpu.r[7]);
            // And off the main thread the turn comes off too, as it does for
            // -[NSRunLoop runMode:beforeDate:] -- see
            // sendBlocksOutsideTheGuest. The section is not the turn: a
            // thread whose whole body is pool / CFRunLoopRunInMode / drain
            // holds the turn for as long as it lives, and the main context,
            // which needs it for every callback, waits on it for ever. One
            // app's run loop thread is exactly that loop, and its first
            // screen never came up. Not on the main thread, for the reason
            // the synchronous-script wait gives: what the nested turn fires
            // there is guest timers, which would queue behind whoever took
            // the turn meanwhile.
            drainMainQueueInTurn(mode ? (CFStringRef)mode : kCFRunLoopDefaultMode);
            const LentTurn lent =
                NSThread.isMainThread ? LentTurn{} : lendGuestTurn();
            {
                HostCall out(*this);
                const LoopTurn turning(true);
                res = CFRunLoopRunInMode(
                    mode ? (CFStringRef)mode : kCFRunLoopDefaultMode, secs,
                    cpu.r[3] != 0);
            }
            regainGuestTurn(lent);
        }
        returnToGuest(interpreter, static_cast<uint32_t>(res));
        r.handled = true;
        return r;
    }
    }  // and on into case 110
    case 110: {
    if (sym == "_CFRunLoopRun") {
        // A bounded turn on the main thread and the real thing on any other;
        // see guestCFRunLoopRun. Nothing is returned: it is a void function,
        // and the zero is only the frame going home.
        guestCFRunLoopRun(cpu.r[7]);
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    if (sym == "_CFRunLoopStop") {
        // The real call, and written by hand only for what it does first: a
        // stop sent to a loop that a guest thread's CFRunLoopRun is turning is
        // written down where that run will find it, because the run is made
        // of passes and CoreFoundation drops a stop that lands between two.
        // See guestCFRunLoopStop.
        guestCFRunLoopStop((const void*)objectFor(cpu.r[0]));
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 111
    case 111: {
    // IOS32_NETWATCH, for the two lines below that say what became of a
    // socket made here; the libc bridge's own lines are netWatchSay's.
    auto plainSocketWatch = [] {
        static const bool on = [] {
            const char* v = getenv("IOS32_NETWATCH");
            return v && *v && strcmp(v, "0") != 0;
        }();
        return on;
    };
    if (sym == "_CFSocketCreate") {
        // A socket made with no callbacks is a descriptor with an object
        // round it: nothing is ever called back, no run-loop source is made
        // of it, and what its maker does next is connect it, ask it for the
        // descriptor and send and receive on that. So that one is made, as
        // the device made it. The descriptor is opened through the libc
        // bridge's own socket(), which leaves it the guest's the way one the
        // guest opened is -- non-blocking underneath, deaf to SIGPIPE, known
        // to send, recv, setsockopt, select and close -- and the host's
        // object is made over it and told not to close it: the close is the
        // libc bridge's too, from _CFSocketInvalidate below.
        // IOS32_CFSOCKET_PLAIN=0 answers NULL to these as well.
        //
        // The family, type and protocol left at zero are the ones the
        // framework fills in: PF_INET, a stream, and TCP or UDP by the type.
        static const bool plain = [] {
            const char* v = getenv("IOS32_CFSOCKET_PLAIN");
            return !(v && v[0] == '0');
        }();
        // IOS32_NETWATCH says each one made, and at its invalidation whether
        // it had a peer: the connect between the two is the framework's.
        const uint32_t sp = cpu.sp();
        const bool asked_for_callbacks =
            memory_.regionEnd(sp) < static_cast<uint64_t>(sp) + 4 || memory_.read<uint32_t>(sp) != 0;
        if (plain && !asked_for_callbacks) {
            int family = static_cast<int32_t>(cpu.r[1]);
            int type = static_cast<int32_t>(cpu.r[2]);
            int protocol = static_cast<int32_t>(cpu.r[3]);
            if (family <= 0) family = PF_INET;
            if (family == PF_INET) {
                if (type <= 0) type = SOCK_STREAM;
                if (protocol <= 0 && type == SOCK_STREAM) protocol = IPPROTO_TCP;
                if (protocol <= 0 && type == SOCK_DGRAM) protocol = IPPROTO_UDP;
            }
            // The libc bridge reads its arguments where the guest left them
            // for socket(), and answers in r0 with the guest's errno set.
            cpu.r[0] = static_cast<uint32_t>(family);
            cpu.r[1] = static_cast<uint32_t>(type);
            cpu.r[2] = static_cast<uint32_t>(protocol);
            std::string why;
            const bool opened = libc_.call("_socket", interpreter, *this, &why);
            const int fd = opened ? static_cast<int32_t>(cpu.r[0]) : -1;
            CFSocketRef made = nullptr;
            if (fd >= 0) {
                made = callOutsideTheBridge(*this, false, [&] {
                    CFSocketRef s = CFSocketCreateWithNative(kCFAllocatorDefault, fd,
                                                             kCFSocketNoCallBack, nullptr, nullptr);
                    if (s) {
                        CFSocketSetSocketFlags(
                            s, CFSocketGetSocketFlags(s) &
                                   ~static_cast<CFOptionFlags>(kCFSocketCloseOnInvalidate));
                    }
                    return s;
                });
            }
            if (made) {
                // Kept, with a reference of this side's, until it is
                // invalidated or the session ends: that is what says whose
                // descriptor an invalidation closes, and a pointer that is
                // held is not one the allocator gives to another socket.
                // The framework answers the socket it already has for a
                // descriptor, so one the guest closed by number and the
                // kernel gave out again arrives here a second time.
                auto [at, fresh] = plain_sockets_.emplace((const void*)made, fd);
                if (fresh) CFRetain(made);
                else at->second = fd;
                if (plainSocketWatch()) {
                    NSLog(@"ios32: net: CFSocketCreate with no callbacks -> descriptor %d", fd);
                }
                returnToGuest(interpreter, handleFor((void*)made));
                r.handled = true;
                return r;
            }
            if (fd >= 0) {
                cpu.r[0] = static_cast<uint32_t>(fd);
                libc_.call("_close", interpreter, *this, &why);
            }
        }
    }
    if (sym == "_CFSocketCreate" || sym == "_CFSocketCreateWithNative" ||
        sym == "_CFSocketCreateWithSocketSignature" ||
        sym == "_CFSocketCreateConnectedToSocketSignature") {
        // NULL, which is a real answer and the reason this is here rather than
        // absent: CFSocketCreate returns NULL when it cannot make the socket,
        // so a caller has to have a path for it. Left unbridged the call ends
        // the callback it is in instead, and the guest reads back whatever its
        // own frame last spilled where the socket was going -- a guest that
        // then messages that takes the process down, which is a worse answer to
        // "no sockets here" than the one the API already defines.
        //
        // No sockets that call back here: a CFSocket made with callbacks is a
        // run-loop source calling back into guest code from wherever
        // CoreFoundation feels like, and nothing in this bridge is ready to be
        // entered that way. One made with none is made above.
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    if (sym == "_CFSocketInvalidate") {
        // The framework's own call, made as the generated one was: outside
        // the section with the turn lent, because it waits for the socket's
        // lock and the socket manager's. Written by hand for what follows it:
        // a socket made above was told not to close its descriptor, and the
        // device's did close it here. The close is the libc bridge's, so what
        // that side knew of the descriptor goes with it and a send on the
        // number afterwards is EBADF.
        const uint32_t word = cpu.r[0];
        bool an_object = false;
        void* token = word ? tokenFor(word, &an_object) : nullptr;
        if (!token || !an_object) {
            noteRefusedToken("_CFSocketInvalidate", 1, word);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (tokenKindDiffers(token, CFSocketGetTypeID())) {
            noteWrongKindToken("_CFSocketInvalidate", 1, word, token);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        CFSocketRef socket = (CFSocketRef)token;
        // Held across the call: the turn is lent for it, and another thread
        // of the guest's may release the socket meanwhile.
        CFRetain(socket);
        callOutsideTheBridge(*this, true, [&] { CFSocketInvalidate(socket); });
        auto it = plain_sockets_.find((const void*)socket);
        if (it != plain_sockets_.end()) {
            const int fd = it->second;
            plain_sockets_.erase(it);
            CFRelease(socket);  // the reference the table held
            if (plainSocketWatch()) {
                // The connect was the framework's and is in no log of the
                // libc bridge's: whether it came to anything is said here,
                // by whether the descriptor has a peer as it goes.
                struct sockaddr_storage peer {};
                socklen_t len = sizeof peer;
                char text[INET6_ADDRSTRLEN] = "";
                int port = -1;
                if (::getpeername(fd, reinterpret_cast<struct sockaddr*>(&peer), &len) == 0) {
                    if (peer.ss_family == AF_INET) {
                        const auto* in = reinterpret_cast<const struct sockaddr_in*>(&peer);
                        inet_ntop(AF_INET, &in->sin_addr, text, sizeof text);
                        port = ntohs(in->sin_port);
                    } else if (peer.ss_family == AF_INET6) {
                        const auto* in6 = reinterpret_cast<const struct sockaddr_in6*>(&peer);
                        inet_ntop(AF_INET6, &in6->sin6_addr, text, sizeof text);
                        port = ntohs(in6->sin6_port);
                    }
                }
                if (port >= 0) {
                    NSLog(@"ios32: net: CFSocketInvalidate closes descriptor %d, connected to "
                          @"%s port %d",
                          fd, text, port);
                } else {
                    NSLog(@"ios32: net: CFSocketInvalidate closes descriptor %d, which had no "
                          @"peer",
                          fd);
                }
            }
            // close() answers in r0 and sets the guest's errno for a
            // descriptor the guest closed itself; neither is this call's to
            // say, and it answers nothing.
            cpu.r[0] = static_cast<uint32_t>(fd);
            std::string why;
            libc_.call("_close", interpreter, *this, &why);
        }
        CFRelease(socket);
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 112
    // The guest's own log, in both of the shapes it is written in.
    //
    // This used to swallow NSLog without reading it -- "variadic and rarely
    // load-bearing" -- and the second half of that is the part that was wrong.
    // What an app of this era says about itself it says here: seven of the
    // twenty-six staged apps call NSLogv, most of them through a logging
    // category of their own that takes a `...`, builds a va_list and forwards
    // it. Swallowing threw away the one running commentary these apps offer,
    // which is why it is written out now instead.
    //
    // The two differ only in where the arguments are. NSLog's are a call
    // frame: r1 onwards and then the stack, because r0 is the format. NSLogv's
    // are a va_list, which is a *pointer into guest memory* at the next
    // argument -- four-byte words laid out by the guest's compiler -- and
    // handing that pointer to Foundation is the bug formatFromGuestVaList
    // exists to stop: Foundation would walk it as an arm64 va_list and take
    // two guest words for every `%@`. See the note there, and
    // -[NSString initWithFormat:arguments:], which met it first.
    case 112: {
    if (sym == "_NSLog" || sym == "_NSLogv") {
        id fmt_obj = (id)objectFor(cpu.r[0]);
        if (fmt_obj) {
            const std::string fmt = [[fmt_obj description] UTF8String] ?: "";
            const std::string built =
                sym == "_NSLogv" ? formatFromGuestVaList(fmt, cpu.r[1])
                                 : formatFromGuest(fmt, interpreter, 1);
            // Bounded, like every other native -> guest trace here. A guest
            // that logs once per frame logs sixty times a second, and NSLog on
            // a phone is a round trip to the unified log -- so a run that is
            // otherwise fine must not be slowed by its own commentary. The
            // count is high enough that no app's launch reaches it.
            if (++guest_logs_ <= 4096) {
                NSLog(@"ios32: guest: %s", built.c_str());
            } else if (guest_logs_ == 4097) {
                NSLog(@"ios32: the guest has logged 4096 lines; the rest are "
                      @"suppressed");
            }
        }
        // Both return void, so nothing is put in r0 that the guest will read.
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 113

    // Objective-C runtime helpers the compiler emits for synthesised property
    // accessors.
    //
    // These cannot forward to the real objc_setProperty/objc_getProperty. A
    // guest object's ivar slot is four bytes wide -- class_addIvar was given
    // the guest's size -- so a native implementation storing an eight-byte id
    // would run straight into the next ivar. The slot has to hold the guest's
    // 32-bit token, which means doing the store here.
    case 113: {
    if (sym == "_objc_setProperty" || sym == "_objc_setProperty_atomic" ||
        sym == "_objc_setProperty_nonatomic" ||
        sym == "_objc_setProperty_atomic_copy" ||
        sym == "_objc_setProperty_nonatomic_copy") {
        uint32_t self_h = cpu.r[0];
        id self_obj = (id)objectFor(self_h);
        if (!self_obj) {
            r.error = "objc_setProperty on a receiver that is not an object";
            return r;
        }
        // Two argument orders live under these five names, not one.
        //
        //   objc_setProperty(self, _cmd, ptrdiff_t offset, id value,
        //                    BOOL atomic, BOOL copy)
        //   objc_setProperty_{atomic,nonatomic}[_copy](self, _cmd, id value,
        //                                             ptrdiff_t offset)
        //
        // -- value first and offset last in the four specialised forms, which
        // is what lets a synthesised setter tail-call one with its own argument
        // already in r2 and nothing to do but load the ivar offset into r3.
        // Read the other way round, the setter writes the *offset* into the
        // object at an offset equal to the *pointer* being assigned.
        //
        // A guest can die of it on the first alert it raises: the setter
        // for its title is four instructions -- load the ivar
        // offset into r3 and branch -- and with a nil title the bridge took
        // offset 0 and the ivar offset as the value, which went into the
        // object's first word. That word is the native isa; messageable() then
        // masked it and the host faulted in objc_class::demangledName. Its
        // sibling for the message is the same bug the other way, writing a
        // small number a megabyte or more past the object. A guest can have
        // dozens of synthesised setters that go through these four names.
        //
        // The six-argument form really does have offset in r2, and a guest
        // can use both: a method of its own can call it
        // with MOV R3, R2 and the offset in R2.
        const bool six = sym == "_objc_setProperty";
        int32_t offset = static_cast<int32_t>(six ? cpu.r[2] : cpu.r[3]);
        uint32_t value_h = six ? cpu.r[3] : cpu.r[2];
        bool copy = sym.find("_copy") != std::string::npos;
        if (six) copy = memory_.read<uint32_t>(cpu.sp() + 4) != 0;
        uint32_t slot_addr = self_h + static_cast<uint32_t>(offset);
        uint32_t old = memory_.read<uint32_t>(slot_addr);
        // Every store of a frame address, whatever this side decides to do
        // with it. The two ends already say when a copy was refused and when
        // an ivar hands one back, and between them was a gap: a property that
        // holds a frame address without either having fired means the store
        // never came through here at all, and knowing that is what tells the
        // two halves of the search apart.
        if (onGuestStack(value_h)) {
            static uint32_t framed = 0;
            if (++framed <= 20) {
                const uint64_t end = memory_.regionEnd(value_h);
                NSLog(@"ios32: %s %#x is given the frame address %#x for the "
                      @"property at +%d (copy %d, first word %#x, from %#x)",
                      object_getClassName(self_obj), self_h, value_h, offset,
                      copy ? 1 : 0,
                      end >= value_h + 4u ? memory_.read<uint32_t>(value_h) : 0,
                      cpu.lr() & ~1u);
            }
        }
        // What the slot is about to hold, in the guest's own terms. Usually a
        // handle for the object that was retained or copied -- but not always,
        // because not everything a copy property is assigned is an object.
        //
        // Which is why the resolution below is on spec: the two branches after
        // it exist precisely because the word may turn out to be a block or
        // neither, and a word that is neither is answered here rather than
        // reported as something the guest called an object. See AskedOnSpec.
        //
        // And nothing at all for what a retain property holds already, as the
        // runtime has it: retained here and given back nowhere, it was held
        // once more for every time.
        if (!copy && value_h == old) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        const AskedOnSpec guessing;
        uint32_t stored_token = 0;
        id value = nullptr;
        // Whether the slot took a reference to a heap block copy of ours,
        // which the one it held is to give back even where it is the same
        // copy: a literal copied again is handed the copy it had.
        bool took_block = false;
        if (value_h && isCountedGuestBlock(value_h)) {
            // A heap copy of ours, which a copy property copies and a retain
            // property retains -- for a heap block both are one more
            // reference -- and nothing at all where the slot holds it
            // already. See block_counts.mm.
            took_block = old != value_h;
            stored_token = took_block ? retainGuestBlock(value_h) : value_h;
        } else if (!copy && countSwiftObject(value_h, true)) {
            // An object Swift counts, by its own -retain; see swift_counts.mm.
            stored_token = value_h;
        } else if (value_h && guestBytesClass(value_h) &&
            sendToGuestBytes(value_h, copy ? "copyWithZone:" : "retain", 0, &stored_token)) {
            // The guest's own bytes with one of its classes first, which the
            // device's objc_setProperty sends -copyWithZone: or -retain like
            // any other value: the guest's method, and the property holds
            // what it answered. A block literal of a blocks runtime the app
            // carries is one, and its -copyWithZone: is that runtime's
            // Block_copy -- asked before the literal is taken for something
            // in a frame that nothing here can copy. See guestBytesClass.
        } else if (value_h && blockCopyForGuest(value_h, &stored_token)) {
            took_block = isCountedGuestBlock(stored_token);
            // A block literal, which is what a copy property most often gets
            // that is not an object: guest bytes in the frame that built it,
            // carrying the guest's own __NSConcreteStackBlock rather than a
            // class. Block_copy is what the compiler asked for here and the
            // frame is gone the moment the setter returns, so the literal is
            // moved onto the guest heap and the property holds that -- a block
            // the guest can still invoke once the stack has been reused.
            //
            // Asked *first*, before the object test, and that order is the
            // whole of the fix. A guest block literal is four bytes of guest
            // memory whose first word is a cell this side bound, and
            // messageable() will say yes to it -- so the object branch used to
            // win, send -copy to a block that is not a host object, and get
            // the same pointer back; handleFor then mapped that pointer to the
            // address it came from and the property was left holding the frame
            // it was supposed to be rescued from.
            //
            // AFNetworking is where it shows: it stores the app's
            // completion handler in an AFURLSessionManagerTaskDelegate, the
            // frame is reused, and when the response arrives the guest calls
            // through the fourth word of what is now somebody else's stack --
            // landing in the middle of an unrelated method, with that method's
            // frame nowhere.
            //
            // Safe to ask first because stackBlockSize is exact: it demands
            // the literal's first word be the one cell __NSConcreteStackBlock
            // was bound to, which no object's isa ever is.
        } else if ((value = (id)objectFor(value_h)) && messageable(value)) {
            id kept = copy ? [value copy] : [value retain];
            stored_token = handleFor((void*)kept);
            // The property's reference is the guest's, and a host object's
            // references are counted; see guestTookReference. A copy is a
            // different object, so it is the one written down.
            if (ledgered(stored_token)) guestTookReference(kept);
            else if (!copy) guestInstanceRetained(kept);
        } else if (value_h) {
            // Neither. Kept as it stands rather than refused: the guest is
            // entitled to its own pointer back, and a property store is a poor
            // place to decide that a whole method has failed.
            static uint32_t odd = 0;
            if (++odd <= 20) {
                // With its first word, because that is what decides which of
                // the two it failed to be, and with a word for a frame
                // address: a copy property given one keeps a pointer that is
                // certain to be reused, which is a crash the guest takes much
                // later and somewhere else entirely.
                const uint64_t end = memory_.regionEnd(value_h);
                NSLog(@"ios32: property at +%d set to %#x, which is neither an "
                       "object nor a block (first word %#x, from %#x)%s",
                      offset, value_h,
                      end >= value_h + 4u ? memory_.read<uint32_t>(value_h) : 0,
                      cpu.lr() & ~1u,
                      onGuestStack(value_h)
                          ? " -- and it is in a frame, which will be reused"
                          : "");
            }
            stored_token = value_h;
        }
        memory_.write<uint32_t>(slot_addr, stored_token);
        if (old && isCountedGuestBlock(old)) {
            // The slot's reference to the copy it held, given back after the
            // store as the runtime gives it back.
            if (old != stored_token || took_block) releaseGuestBlock(old, "objc_setProperty");
        } else if (old && old != value_h && old != stored_token && !countSwiftObject(old, false)) {
            id prev = (id)objectFor(old);
            // Never a shell's: the shell table owns that reference and the
            // guest's counts are its own. See objc_storeStrong, which also
            // says why a host object is let go of only where the guest has a
            // reference to give back.
            if (prev && messageable(prev) && !shell_objects_.count(old) &&
                (!ledgered(old) || guestMayRelease(prev))) {
                guestLetGoOfItsLast(prev);
                [prev release];
            } else if (guestBytesClass(old)) {
                // And the guest's own -release for what the slot held, where
                // that was such bytes.
                sendToGuestBytes(old, "release", 0, nullptr);
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 114
    case 114: {
    if (sym == "_objc_getProperty") {
        uint32_t self_h = cpu.r[0];
        int32_t offset = static_cast<int32_t>(cpu.r[2]);
        uint32_t v = objectFor(self_h)
                         ? memory_.read<uint32_t>(self_h + static_cast<uint32_t>(offset))
                         : 0;
        // An ivar holding a frame address is always a bug, and this is the
        // moment it becomes one: the guest is about to use the answer, and by
        // then the frame belongs to somebody else. It is the converse of the
        // setter's check above and completes the pair -- between them they say
        // whether the address was stored wrong or arrived wrong.
        //
        // A guest built on AFNetworking reads such an address out of an
        // AFURLSessionManagerTaskDelegate's completionHandler, calls through
        // its fourth word, and lands in the middle of an unrelated method
        // with somebody else's stack pointer.
        if (onGuestStack(v)) {
            static uint32_t framed = 0;
            if (++framed <= 20) {
                NSLog(@"ios32: the property at +%d of %s %#x holds %#x, which "
                      @"is a frame this side reuses (asked from %#x)",
                      offset, object_getClassName((id)objectFor(self_h)), self_h,
                      v, cpu.lr() & ~1u);
            }
        }
        // An atomic getter's answer is retained before anything else can take
        // it out of the ivar, and autoreleased: another thread's setter lets
        // go of the old value the moment it has stored the new one, and the
        // reader was left with an object that had gone. Inside the section
        // the setter runs in, like the read.
        //
        // The two halves apart, as the runtime makes them: retained, and then
        // returned as what the caller owns. objc_retainAutoreleaseReturnValue
        // is not the same, since to a caller that is about to retain the
        // answer itself it hands over no reference at all, and the setter
        // came in between.
        if ((cpu.r[3] & 0xFFu) && v && countSwiftObject(v, true)) {
            autoreleaseSwiftObject(v);
        } else if ((cpu.r[3] & 0xFFu) && v) {
            if (!kept_answer_import_) {
                auto import = [&](const char* name) {
                    return loader_.importIndexForTrap(loader_.trapForSymbol(name)) + 1;
                };
                kept_retain_import_ = import("_objc_retain");
                kept_answer_import_ = import("_objc_autoreleaseReturnValue");
            }
            if (kept_retain_import_ && kept_answer_import_) {
                cpu.r[0] = v;
                dispatchBody(interpreter, kept_retain_import_ - 1);
                cpu.r[0] = v;
                return dispatchBody(interpreter, kept_answer_import_ - 1);
            }
        }
        returnToGuest(interpreter, v);
        r.handled = true;
        return r;
    }
    }  // and on into case 115
    // The same family's copy for a struct property. Nothing crosses here: both
    // pointers are the guest's and the width is the guest's own, so this is
    // guest bytes to guest bytes. The bridge's section, which every one of
    // these is made inside, is the lock the real one takes. Unbridged it ended
    // the callback it was reached from, which can be a whole frame.
    case 115: {
    if (sym == "_objc_copyStruct") {
        uint32_t dst = cpu.r[0], src = cpu.r[1], size = cpu.r[2];
        if (dst && src && size && memory_.regionEnd(dst) - dst >= size &&
            memory_.regionEnd(src) - src >= size) {
            memmove(memory_.host(dst), memory_.host(src), size);
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 116
    case 116: {
    // What an object that must die on the main thread hands to
    // dispatch_async_f there, with itself as the context: its dealloc, sent.
    if (sym == "__objc_deallocOnMainThreadHelper") {
        if (id o = (id)objectFor(cpu.r[0])) ((void (*)(id, SEL))objc_msgSend)(o, sel_registerName("dealloc"));
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    if (sym == "_objc_enumerationMutation") {
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 117

    // What a guest of this age installs to write its own crash report. Taken
    // and dropped: the handler is guest code, and the moment it would be
    // called is the moment the process is ending -- with the raise already
    // past every frame this side could have caught it in, and the guest's own
    // unwinder unbridged. A guest that calls this from
    // application:didFinishLaunchingWithOptions: and finds no bridge ends
    // that method and then calls exit(0): a black screen for one function it
    // never needed an answer from.
    //
    // Answered rather than left to trap, because "no handler installed" is a
    // state the API already defines and NSGetUncaughtExceptionHandler exists
    // to report. What the guest wanted from it -- some account of how the app
    // died -- it gets from this side instead; see onGuestDeath.
    case 117: {
    if (sym == "_NSSetUncaughtExceptionHandler") {
        uncaught_handler_ = cpu.r[0];
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 118
    case 118: {
    if (sym == "_NSGetUncaughtExceptionHandler") {
        returnToGuest(interpreter, uncaught_handler_);
        r.handled = true;
        return r;
    }
    }  // and on into case 119

    // A selector named at run time. The guest holds a SEL as the address of
    // its own name, so this is the name copied into guest memory rather than
    // anything the native runtime hands out -- see guestSelector.
    case 119: {
    if (sym == "_sel_getUid" || sym == "_sel_registerName") {
        uint32_t p = cpu.r[0];
        uint32_t end = p ? memory_.regionEnd(p) : 0;
        const char* name = p ? reinterpret_cast<const char*>(memory_.host(p)) : nullptr;
        uint32_t out = 0;
        if (name && end > p && strnlen(name, end - p) < end - p) out = guestSelector(name);
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    }  // and on into case 120

    // How a class that is in no __objc_classlist comes to exist. Swift
    // instantiates a generic's metadata at run time -- laying the class_t out
    // itself, here in the guest heap -- and hands it to the runtime through
    // this. Materialised the same way a class out of an image is, so the host
    // has something it can message and retain, and answered with the guest's
    // own address, because that is already the word in every instance's first
    // four bytes and what the guest goes on comparing against.
    // A class the guest builds by hand at run time -- Google Analytics makes
    // one on a queue during a guest's launch. The pair is made on this
    // side under the session's prefix, the way materialiseClass names its
    // classes, and instances come out of the guest heap for the same reason
    // every synthesised class's do: the guest reaches ivars by arithmetic on
    // a 32-bit self. class_addMethod is already bridged, so the rest of the
    // guest's dance lands on machinery that exists.
    case 120: {
    if (sym == "_objc_allocateClassPair") {
        Class super = (Class)objectFor(cpu.r[0]);
        if (!super) super = (Class)classForGuestAddress(cpu.r[0]);
        const std::string name = guestString(cpu.r[1]);
        Class made = nil;
        // Nil for a name this session already has a class under, as on the
        // device. The process is another matter: a class cannot be unmade, so
        // an earlier launch of this app leaves every pair it made registered.
        // MonoTouch makes its notification handler, its control
        // proxies and its delegates this way. Relaunched, every one of them
        // came back nil, [nil alloc] followed, and Mono threw "Failed to
        // create a instance of the native type 'NSObject'" at the first
        // AddObserver. A leftover name gets the numbered form the image's own
        // classes use, which guestVisibleClassName reads back without the
        // number, and classes_by_guest_name_ is what objc_getClass resolves
        // the guest's name through.
        if (!name.empty() && !classForGuestName(name)) {
            const std::string prefix = classPrefix();
            std::string reg = prefix + name;
            // Taken means registered: the hook would call `Foo_Bar` taken
            // whenever the app has a `Bar`, and the guest would be told nil
            // for a name nothing holds.
            for (int n = 2; n < 64 && classNameIsRegistered(reg.c_str()); ++n) {
                reg = prefix + std::to_string(n) + "_" + name;
            }
            // A guest can be relaunched more often than that in one process: the
            // session's own number, which no earlier launch can have used.
            if (classNameIsRegistered(reg.c_str())) {
                reg = prefix + std::to_string(1000 + session_) + "_" + name;
            }
            if (!classNameIsRegistered(reg.c_str())) {
                made = allocateClassPairAsRegistered(super ? super : [NSObject class],
                                                     reg.c_str(), cpu.r[2]);
            }
        }
        if (made) {
            // A pair made below a framework class carries the same room an
            // image's class there does; see frameworkIvarCell.
            if (super && !isSynthesisedClass((const void*)super))
                addFrameworkIvarRoom((void*)made, (void*)super);
            class_addMethod(object_getClass(made),
                            sel_registerName("allocWithZone:"),
                            (IMP)guestAllocWithZone, "@@:^{_NSZone=}");
            class_addMethod(made, sel_registerName("dealloc"), (IMP)guestDealloc,
                            "v@:");
            classes_by_guest_name_[name] = (void*)made;
            synthesised_classes_.insert((const void*)made);
        }
        returnToGuest(interpreter, made ? handleFor((void*)made) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 121
    case 121: {
    // A new superclass for a class this side made, which is all the
    // deprecated call can be allowed to move.
    if (sym == "_class_setSuperclass") {
        Class cls = (Class)objectFor(cpu.r[0]);
        Class super = (Class)objectFor(cpu.r[1]);
        if (!super) super = (Class)classForGuestAddress(cpu.r[1]);
        Class was = nil;
        if (cls && super && synthesised_classes_.count((const void*)cls)) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            was = class_setSuperclass(cls, super);
#pragma clang diagnostic pop
            // It may be a thread class now, or have stopped being one; see
            // plainThreadShellBytes, which counts classes and not changes.
            guest_thread_classes_seen_ = SIZE_MAX;
        }
        returnToGuest(interpreter, was ? handleFor((void*)was) : 0u);
        r.handled = true;
        return r;
    }
    // An ivar on a pair this side made, before it is registered. Instances
    // come out of the guest heap sized by the host's class, and the guest
    // finds the ivar through ivar_getOffset -- so the host laying it out with
    // the guest's own size and alignment is what keeps the two in step.
    //
    // A pointer, though, is four bytes over there and eight here, and passed
    // on as `@` the four reserved were read and written as eight: key-value
    // coding sets an outlet straight into an ivar of that type, so connecting
    // one ran four bytes into the next, and connecting the next read that as
    // its old value and autoreleased it. A runtime-built view controller with
    // two outlets ended the launch in its nib. Such an ivar is registered as
    // the image's classes register every ivar -- opaque, the guest's size --
    // and what it holds and was declared as is written down when the class is
    // registered. See materialiseClass.
    if (sym == "_class_addIvar") {
        Class cls = (Class)objectFor(cpu.r[0]);
        const std::string name = guestString(cpu.r[1]);
        const uint32_t size = cpu.r[2];
        const uint8_t alignment = static_cast<uint8_t>(cpu.r[3]);
        const std::string types = guestString(memory_.read<uint32_t>(cpu.sp()));
        // And a long, which is a word over there as well: registered as `l`,
        // key-value coding set eight bytes into the four.
        const bool pointer = !types.empty() && strchr("@#:*^lL", types[0]) != nullptr;
        const std::string enc = pointer && size != sizeof(void*)
                                    ? "[" + std::to_string(size) + "c]"
                                    : types.empty() ? std::string("?") : types;
        const bool ok = cls && !name.empty() && synthesised_classes_.count((const void*)cls) &&
                        class_addIvar(cls, name.c_str(), size, alignment, enc.c_str());
        // A pair is counted among the guest's classes from the moment it is
        // made, which is before it has this: what was read of the guest's
        // thread classes is read again. See plainThreadShellBytes.
        if (ok) guest_thread_classes_seen_ = SIZE_MAX;
        if (ok && enc != types) {
            const bool object = size == 4 && types[0] == '@' && types.compare(0, 2, "@?") != 0;
            run_time_ivars_[(const void*)cls].push_back({name, types, object});
        }
        returnToGuest(interpreter, ok ? 1u : 0u);
        r.handled = true;
        return r;
    }
    if (sym == "_objc_registerClassPair") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (cls && object_isClass((id)cls)) {
            objc_registerClassPair(cls);
            noteClassRegistered((const void*)cls);
            // The ivars registered opaque above, now that their Ivars hold
            // still: which hold a handle, what each was declared as, and the
            // key-value coding fallback that reads them.
            auto waiting = run_time_ivars_.find((const void*)cls);
            if (waiting != run_time_ivars_.end()) {
                bool any_object = false;
                for (const RunTimeIvar& w : waiting->second) {
                    Ivar iv = class_getInstanceVariable(cls, w.name.c_str());
                    if (!iv) continue;
                    if (w.object) {
                        object_ivars_.insert((const void*)iv);
                        any_object = true;
                    }
                    // Or a scalar or a struct the fallback sets and reads;
                    // see guestKeyKind.
                    if (keyValueScalar(w.type) || keyValueStruct(w.type)) any_object = true;
                    ivar_guest_types_[(const void*)iv] = w.type;
                }
                run_time_ivars_.erase(waiting);
                if (any_object) addUndefinedKeyFallback((void*)cls);
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 122
    case 122: {
    if (sym == "_objc_readClassPair") {
        const uint32_t guest_class = cpu.r[0];
        // Once. Swift asks for the same generic's metadata every time it
        // needs it, and materialiseClass answers a class it has already made
        // without reaching the line that records one -- so the second ask did
        // the whole name lookup again, and the launch spent every turn inside
        // look_up_class.
        // Tried once, whatever the answer. A refusal is not recorded
        // anywhere, so without this the second ask about a class that cannot
        // be made did the whole name lookup again -- and Swift asks about the
        // same generic every time it needs it, which put look_up_class
        // between the guest and most of its instructions.
        static std::unordered_set<uint32_t> tried;
        if (guest_class && memory_.isMapped(guest_class) &&
            tried.insert(guest_class).second &&
            guest_classes_.find(guest_class) == guest_classes_.end() &&
            !loader_.images().empty()) {
            if (void* made = materialiseClass(
                    guest_class, *loader_.images().front().first, 0)) {
                guest_classes_.emplace(guest_class, made);
            }
        }
        returnToGuest(interpreter, guest_class);
        r.handled = true;
        return r;
    }
    }  // and on into case 123
    // The classes in the process, answered as the guest's own and only those.
    //
    // Not a shortcut. A program of this era calls this to find *its* classes:
    // the ones that conform to a protocol it declared, or descend from a base
    // it wrote, so that it can register them without naming each. The host's
    // ten thousand are not its program, and handing them over is worse than
    // useless -- handleFor would have to build a shadow class for every one of
    // them, because a Swift guest reads a class rather than messaging it, and
    // that is ten thousand allocations to answer a question about none of
    // them. Which is why the count is the guest's count too: a caller that
    // sizes a buffer from the first call and fills it on the second gets a
    // list that fits.
    case 123: {
    if (sym == "_objc_getClassList" || sym == "_objc_copyClassList") {
        // Sorted by guest address, so two runs of the same app enumerate in
        // the same order -- these lists get walked and the first match kept.
        std::vector<uint32_t> own;
        own.reserve(synthesised_guest_.size());
        for (const auto& e : synthesised_guest_) own.push_back(e.second);
        std::sort(own.begin(), own.end());
        const uint32_t n = static_cast<uint32_t>(own.size());
        if (sym == "_objc_getClassList") {
            const uint32_t buf = cpu.r[0];
            const int32_t room = static_cast<int32_t>(cpu.r[1]);
            for (uint32_t i = 0; buf && room > 0 && i < n && i < (uint32_t)room; ++i) {
                const uint32_t at = buf + i * 4;
                if (static_cast<uint64_t>(at) + 4 > memory_.regionEnd(at)) break;
                memory_.write<uint32_t>(at, own[i]);
            }
            returnToGuest(interpreter, n);
        } else {
            const uint32_t out = cpu.r[0];
            if (out && memory_.isWritable(out) &&
                memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
                memory_.write<uint32_t>(out, n);
            }
            uint32_t arr = n ? allocGuest(static_cast<size_t>(n) * 4) : 0;
            for (uint32_t i = 0; arr && i < n; ++i) {
                memory_.write<uint32_t>(arr + i * 4, own[i]);
            }
            returnToGuest(interpreter, arr);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 124
    // The same list by name, which is the form that takes an image path. The
    // path is not checked against anything: the only image whose classes this
    // knows are the guest's own, so a caller asking about its own executable
    // gets the right answer and one asking about a framework gets an empty
    // list rather than a wrong one.
    case 124: {
    if (sym == "_objc_copyClassNamesForImage") {
        std::vector<uint32_t> names;
        for (const auto& e : synthesised_guest_) {
            names.push_back(guestCString(
                guestVisibleClassName(const_cast<void*>(e.first)).c_str()));
        }
        std::sort(names.begin(), names.end());
        const uint32_t n = static_cast<uint32_t>(names.size());
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t arr = n ? allocGuest(static_cast<size_t>(n) * 4) : 0;
        for (uint32_t i = 0; arr && i < n; ++i) {
            memory_.write<uint32_t>(arr + i * 4, names[i]);
        }
        returnToGuest(interpreter, arr);
        r.handled = true;
        return r;
    }
    }  // and on into case 125
    // An instance built in memory the caller already has: all this does is
    // write the isa. The guest's own bytes stay where they are, which is the
    // whole point of the call -- an object in a buffer the caller placed.
    case 125: {
    if (sym == "_objc_constructInstance") {
        const uint32_t cls = cpu.r[0], bytes = cpu.r[1];
        if (!cls || !bytes ||
            static_cast<uint64_t>(bytes) + 4 > memory_.regionEnd(bytes)) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // The isa the guest will read back is the word it gave us, not a
        // handle: this object is the guest's memory and the guest walks it.
        // objc_destructInstance, already answered above, is the other half.
        memory_.write<uint32_t>(bytes, cls);
        returnToGuest(interpreter, bytes);
        r.handled = true;
        return r;
    }
    }  // and on into case 126
    // A class whose storage the caller allocated itself, rather than one the
    // runtime made. Same shape as objc_readClassPair above and answered the
    // same way: the guest's class_t is materialised into a stand-in this side
    // can register methods on. The superclass and name arguments are already
    // in the guest's own class_t, which is where materialiseClass reads them.
    case 126: {
    if (sym == "_objc_initializeClassPair") {
        const uint32_t guest_class = cpu.r[2];
        if (guest_class && memory_.isMapped(guest_class) &&
            guest_classes_.find(guest_class) == guest_classes_.end() &&
            !loader_.images().empty()) {
            if (void* made = materialiseClass(
                    guest_class, *loader_.images().front().first, 0)) {
                guest_classes_.emplace(guest_class, made);
            }
        }
        returnToGuest(interpreter, guest_class);
        r.handled = true;
        return r;
    }
    // The hooks a Swift runtime installs in libobjc, taken and not installed.
    // libswiftCore of Swift 5 asks for both behind a weak import, inside a
    // dispatch_once, so the bound trap made the check pass and the call fail:
    // a guest's first Swift view ended in "no bridge for
    // _objc_setHook_getImageName". What they would hook is the host's own
    // objc_getClass and class_getImageName, which never call guest code, so
    // there is nothing to chain into; the previous hook the guest is handed is
    // none, and it only ever calls that one from inside its own hook.
    if (sym == "_objc_setHook_getImageName" || sym == "_objc_setHook_getClass") {
        const uint32_t out_old = cpu.r[1];
        if (out_old && memory_.isWritable(out_old) &&
            static_cast<uint64_t>(out_old) + 4 <= memory_.regionEnd(out_old))
            memory_.write<uint32_t>(out_old, 0);
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 127
    // Taking a class back out of the runtime, which this does not do.
    //
    // A class the guest made is a stand-in this side registered, and it is
    // reachable from the shells, the handles and the trampolines that were
    // installed on it. Disposing of it would leave every one of those pointing
    // at freed memory for the rest of the session, to reclaim a few hundred
    // bytes. The guest's own class_t is its memory and stays its memory.
    case 127: {
    if (sym == "_objc_disposeClassPair") {
        static uint32_t said = 0;
        if (++said <= 4) {
            NSLog(@"ios32: the guest disposes of a class; it is kept, because "
                  @"this side's stand-in for it is still reachable");
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 128
    // What libobjc calls when an exception escapes an Objective-C frame with
    // nothing to catch it. It is a stop, and it is the guest's stop: reported
    // the way the guest's own uncaught exceptions are rather than by ending
    // the host, which would take the launcher and every other app's session
    // down with it.
    case 128: {
    if (sym == "_objc_terminate") {
        r.error = "objc_terminate: the guest ended on an uncaught exception";
        r.handled = true;
        return r;
    }
    }  // and on into case 129
    case 129: {
    if (sym == "_class_isMetaClass") {
        Class c = (Class)objectFor(cpu.r[0]);
        if (!c) c = (Class)classForGuestAddress(cpu.r[0]);
        returnToGuest(interpreter, c && class_isMetaClass(c) ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 130
    case 130: {
    if (sym == "_class_respondsToSelector" || sym == "_class_getInstanceMethod" ||
        sym == "_class_getClassMethod") {
        Class c = (Class)objectFor(cpu.r[0]);
        if (!c) c = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& cs = cachedSelector(cpu.r[1]);
        SEL sel = (SEL)cs.sel;
        if (!c || !sel) {
            returnToGuest(interpreter, 0);
        } else if (sym == "_class_respondsToSelector") {
            returnToGuest(interpreter, class_respondsToSelector(c, sel) ? 1u : 0u);
        } else {
            Method m = sym == "_class_getInstanceMethod"
                           ? class_getInstanceMethod(c, sel)
                           : class_getClassMethod(c, sel);
            returnToGuest(interpreter, methodHandle(m, c,
                                               sym == "_class_getClassMethod"));
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 131

    // The pool the compiler emits for @autoreleasepool, in place of allocating
    // an NSAutoreleasePool. A guest can push one before it ever reaches
    // UIApplicationMain, which is where main()'s own pool is opened -- so
    // unbridged the app died on its first instruction that mattered and
    // showed nothing at all.
    //
    // Forwarded to the real pool rather than faked, because the guest uses it
    // to bound memory in loops and a pop that drained nothing would leave that
    // memory to the host's own drain, whenever that came.
    //
    // But popped only in the order pushed. The host's pool stack belongs to the
    // whole process and a pop takes everything above its token with it, so a
    // guest that loses track of its own -- easily done, since a guest callback
    // is entered and left between the push and the pop -- would drain pools
    // this side is standing in. Out of order the pop is dropped instead: the
    // objects it would have freed are freed at the next drain, which costs
    // memory, and the alternative costs the process.
    // ---- the ARC runtime
    //
    // Every retain and release a compiler emits for an app built with ARC, and
    // an app of this era that was is not exotic: one traps on
    // objc_release in the sixth of its twenty-five static initialisers and on
    // objc_retainAutoreleasedReturnValue in the twenty-fourth, before its
    // delegate has run.
    //
    // Each one takes and answers with the guest's own word for the object, so
    // a token stays a token and a guest-window address stays an address: what
    // moves is the reference count on this side. objectFor is the only thing
    // that turns either into something to retain, and it answers nil for a
    // word that is neither -- which is the right answer here, because ARC's
    // functions are all defined to ignore nil.
    // objc_retainBlock is _Block_copy, and it was being answered as a retain.
    //
    // ARC emits it exactly where a literal has to outlive the frame it was
    // built in, and copying is not an optimisation there: a block that
    // captured a __block variable carries a pointer to a byref struct in that
    // same frame, and the copy is what moves the struct to the heap and leaves
    // a forwarding pointer behind. Handing the stack literal straight back
    // leaves every holder -- the frame included -- naming a frame that the
    // next callback writes over.
    //
    // A Core Data helper can do exactly this: it builds a __block
    // variable, captures it in a block, `objc_retainBlock`s it and sends
    // -performBlock:. The copy never happened, the frame went, and reading
    // the byref's forwarding pointer back faulted.
    case 131: {
    if (sym == "_objc_retainBlock") {
        // And a heap copy of ours gains a reference, as _Block_copy counts
        // one; ARC gives it back with objc_release. See block_counts.mm.
        const uint32_t block = cpu.r[0];
        const bool literal = block && stackBlockSize(block) != 0;
        const uint32_t copy = retainGuestBlock(block);
        const bool moved = literal && copy != block;
        static uint32_t retained = 0;
        if (++retained <= 20) {
            NSLog(@"ios32: objc_retainBlock %#x -> %#x%s (isa %#x flags %#x, "
                  @"stack isa %#x); sp %#x lr %#x",
                  block, copy, moved ? "" : " (not copied)",
                  block ? memory_.read<uint32_t>(block) : 0,
                  block ? memory_.read<uint32_t>(block + 4) : 0,
                  stackBlockIsa(), cpu.sp(), cpu.lr());
        }
        returnToGuest(interpreter, copy);
        r.handled = true;
        return r;
    }
    }  // and on into case 132
    case 132: {
    if (sym == "_objc_retain" || sym == "_objc_retainAutorelease" ||
        sym == "_objc_retainAutoreleasedReturnValue" ||
        sym == "_objc_unsafeClaimAutoreleasedReturnValue" ||
        sym == "_objc_retainAutoreleaseReturnValue" ||
        sym == "_objc_autorelease" ||
        sym == "_objc_autoreleaseReturnValue" || sym == "_objc_release" ||
        sym == "_objc_retain_x0" || sym == "_objc_releaseAndReturn") {
        const uint32_t word = cpu.r[0];
        // A retain of the literal of a host block this side holds no
        // reference to keeps it: see keepUnownedNativeBlock.
        if (sym != "_objc_release" && sym != "_objc_releaseAndReturn")
            guestKeepsNativeBlock(word);
        // The return handshake, as the runtime makes it. A method returning
        // what it owns ends in objc_autoreleaseReturnValue, and when its
        // caller's next instruction is the marker -- `mov r7, r7` -- the
        // caller is about to take the value back with
        // objc_retainAutoreleasedReturnValue, so the reference is handed over
        // and neither call does anything. On a phone an object an ARC guest
        // returns from a method never reaches a pool and dies where its last
        // local goes; here it lived until the pool drained. Old FMDB counts
        // on the difference: a result set the caller lets go of is what
        // finalises its statement, and -[FMDatabase close] retries
        // SQLITE_BUSY for as long as any statement is open.
        //
        // Kept per thread and per context, and against the word: the two
        // calls are adjacent in the caller, with only the marker between
        // them, and anything else means the handover did not happen.
        struct HandedBack {
            const Interpreter* interpreter = nullptr;
            uint32_t word = 0;
        };
        static thread_local HandedBack t_handed_back;
        bool claim_release = false;
        if (word && (sym == "_objc_autoreleaseReturnValue" ||
                     sym == "_objc_retainAutoreleaseReturnValue")) {
            const uint32_t lr = cpu.lr();
            const uint32_t at = lr & ~1u;
            bool marked = false;
            if (at && memory_.isMapped(at) &&
                memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4) {
                marked = (lr & 1u) ? memory_.read<uint16_t>(at) == 0x463f
                                   : memory_.read<uint32_t>(at) == 0xe1a07007u;
            }
            if (marked) {
                // At +1 for the first: the reference the callee owned is the
                // caller's now. At +0 for the second, which is how the
                // runtime answers it: the caller's retain is then a real one.
                t_handed_back = sym == "_objc_autoreleaseReturnValue"
                                    ? HandedBack{&interpreter, word}
                                    : HandedBack{};
                returnToGuest(interpreter, word);
                r.handled = true;
                return r;
            }
        }
        if (sym == "_objc_retainAutoreleasedReturnValue" ||
            sym == "_objc_unsafeClaimAutoreleasedReturnValue") {
            const HandedBack handed = std::exchange(t_handed_back, HandedBack{});
            if (word && handed.interpreter == &interpreter && handed.word == word) {
                if (sym == "_objc_retainAutoreleasedReturnValue") {
                    returnToGuest(interpreter, word);
                    r.handled = true;
                    return r;
                }
                // Claimed at +0 when it came at +1: the reference is let go
                // here, as the runtime lets it go.
                claim_release = true;
            }
        }
        // A heap copy of ours is a block object, and these are what ARC
        // retains and releases one with: counted as _Block_copy and
        // _Block_release count it, and an autorelease left to the pool the
        // guest has open (see block_counts.mm). A literal, global or in a
        // frame, falls through to the no-op below, as the runtime's
        // retain and release of one are nothing.
        if (word && isCountedGuestBlock(word)) {
            if (sym == "_objc_release" || sym == "_objc_releaseAndReturn" || claim_release) {
                releaseGuestBlock(word, sym.c_str() + 1);
            } else if (sym == "_objc_autorelease" || sym == "_objc_autoreleaseReturnValue") {
                autoreleaseGuestBlock(word);
            } else if (sym == "_objc_retainAutorelease" ||
                       sym == "_objc_retainAutoreleaseReturnValue") {
                retainGuestBlock(word);
                autoreleaseGuestBlock(word);
            } else if (sym != "_objc_unsafeClaimAutoreleasedReturnValue") {
                retainGuestBlock(word);
            }
            returnToGuest(interpreter, word);
            r.handled = true;
            return r;
        }
        // An object Swift counts is sent its own -retain or -release, as the
        // runtime sends it: see swift_counts.mm. Entered as the runtime enters
        // it, by a branch with the caller's return address, so that a chain
        // of objects each letting go of the next is as deep as the guest's own
        // stack -- but for the calls that do more than the one thing.
        if (const SwiftCounting own = swiftCounting(word); own.retain) {
            const bool lets_go = claim_release || sym == "_objc_release" || sym == "_objc_releaseAndReturn";
            const bool later = sym == "_objc_autorelease" || sym == "_objc_autoreleaseReturnValue" ||
                               sym == "_objc_retainAutorelease" || sym == "_objc_retainAutoreleaseReturnValue";
            const bool takes = !lets_go && sym != "_objc_autorelease" && sym != "_objc_autoreleaseReturnValue" &&
                               sym != "_objc_unsafeClaimAutoreleasedReturnValue";
            if ((takes && !later) || sym == "_objc_release") {
                cpu.r[1] = guestSelector(takes ? "retain" : "release");
                cpu.pc() = (takes ? own.retain : own.release) & ~1u;
                r.handled = true;
                return r;
            }
            if (takes || lets_go) countSwiftObject(word, takes);
            if (later) autoreleaseSwiftObject(word);
            returnToGuest(interpreter, word);
            r.handled = true;
            return r;
        }
        // Of any other guest Swift object, one of a class below Objective-C's,
        // no reference on this side is the one these calls are moving. It must
        // also not be *resolved* here any more: objectFor
        // answers a guest string with a fresh host copy now, so an ARC
        // release was destroying the copy it had just been handed -- one
        // alloc, one release, and the main runloop's pool then popped a dead
        // CFString two frames after the tab bar's first layout, every launch.
        //
        // An instance laid out the guest's way starts the same, its own
        // class_t in the first word, and is no Swift object: its count is the
        // stand-in's, and is counted below. See standInForFixedLayout.
        if (word && !isHandle(word) && !Loader::isTrap(word) &&
            memory_.isMapped(word) &&
            memory_.regionEnd(word) >= static_cast<uint64_t>(word) + 8 &&
            !messageable(memory_.base() + word) && !countsStandInFor(word)) {
            returnToGuest(interpreter, word);
            r.handled = true;
            return r;
        }
        id obj = (id)objectFor(word);
        // Asked whether it is an object before it is retained, the way
        // _objc_setProperty already asks.
        //
        // A guest's *global* block is not one. Its isa is whatever
        // __NSConcreteGlobalBlock was bound to, which is a guest-heap cell --
        // that symbol is not in the word list bindClasses works from and is not
        // remembered the way __NSConcreteStackBlock is -- so libobjc reads the
        // 32-bit isa as a 64-bit one, with the block's flags for the high half,
        // and dereferences it. A guest can die there on its first frame:
        // a delegate that hands a global block to a network library whose ARC
        // prologue retains its argument takes the host down in objc_retain
        // on a word like 0x50000000_400010b0.
        //
        // Skipping is also what the runtime does: retain and release of a
        // global block are no-ops. The word still goes back to the guest below.
        if (obj && messageable(obj)) {
            // The ARC half of the ledger the MRC tap in msgSend begins.
            static const char* rcwatch = getenv("IOS32_RCWATCH");
            if (__builtin_expect(rcwatch != nullptr, 0)) {
                const char* cn = object_getClassName(obj);
                if (strstr(cn, rcwatch)) {
                    NSLog(@"ios32: RC %s %#x (%p) %s rc=%ld from %#x", sym.c_str() + 6, word,
                          (void*)obj, cn, (long)CFGetRetainCount((CFTypeRef)obj),
                          cpu.lr() & ~1u);
                }
            }
            // A touch and its event are UIKit's for the sequence and immortal
            // to the guest; see the class gate in msgSend. The same gate here,
            // for the ARC spelling: neither retain nor release touches the
            // real count.
            //
            // And an object that is not one any more is not counted at all.
            // messageable() vouches for a host object by its address alone,
            // and a freed one's isa is whatever malloc wrote there; retaining
            // or releasing it is a fault inside libobjc, which is the
            // launcher's. Its class is asked without a message and must be
            // one the runtime has.
            if (!(reinterpret_cast<uintptr_t>(obj) >> 63) &&
                !isRegisteredClass((const void*)object_getClass(obj))) {
                static int said = 0;
                if (said++ < 8) {
                    NSLog(@"ios32: %s of %#x (%p), whose class is not one; it is gone, and "
                          @"nothing is counted", sym.c_str() + 1, word, obj);
                }
            } else if (uikitOwnsLifetime(obj)) {
                // Nothing to the count either way; the word still goes back.
            } else
            // Against the guest's own ledger; see guestTookReference. A host
            // object's, that is: the ledger counts only what ledgered says it
            // counts, and the guest's own instance is left to its own counts,
            // as objc_storeStrong and a -release message already leave it.
            //
            // It was asked of every object here. An instance's +alloc never
            // writes the ledger, so the release that balanced it was declined
            // and nothing an ARC guest let go of through a local ever died --
            // an FMDB guest's FMStatement kept its sqlite3_stmt, and FMDatabase's
            // -close then looped on SQLITE_BUSY for good.
            if (sym == "_objc_release" || sym == "_objc_autorelease" ||
                sym == "_objc_autoreleaseReturnValue" || claim_release) {
                if (!ledgered(word) || guestMayRelease(obj)) {
                    if (sym == "_objc_release" || claim_release) {
                        guestLetGoOfItsLast(obj);
                        [obj release];
                    } else {
                        guestLeftItToAPool(obj);
                        [obj autorelease];
                    }
                } else {
                    // An autorelease takes nothing off the count a guest
                    // reads back, on a device either.
                    noteDeclinedRelease(obj, object_getClassName(obj), sym.c_str() + 1,
                                        word, sym == "_objc_release" || claim_release);
                }
            } else if (sym == "_objc_retainAutorelease" ||
                       sym == "_objc_retainAutoreleaseReturnValue") {
                [[obj retain] autorelease];
            } else if (sym != "_objc_unsafeClaimAutoreleasedReturnValue") {
                [obj retain];
                if (ledgered(word)) guestTookReference(obj);
                else guestInstanceRetained(obj);
            }
        }
        // All of them answer with what they were given; release answers
        // nothing, and a guest that reads r0 after one gets its own word back
        // rather than a register nobody set.
        returnToGuest(interpreter, word);
        r.handled = true;
        return r;
    }
    }  // and on into case 133
