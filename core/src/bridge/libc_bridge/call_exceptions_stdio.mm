// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: __cxa exceptions and the personalities, then stdio's file functions and inet_*.
    // Room for the thing about to be thrown, and the same room handed back if
    // the constructor that was to fill it threw instead.
    //
    // The prefix goes in front rather than after, which is the whole of the
    // C++ ABI's arrangement: every pointer that travels -- the one the guest
    // holds, the _Unwind_Exception the frames are shown, the one
    // __cxa_begin_catch is given -- names a point inside one allocation, and
    // each is reached from the others by a fixed distance. Out of the guest's
    // own heap, because the guest's exception tables and this side's mapping
    // checks both have to accept the address.
    case 177: {
    if (sym == "___cxa_allocate_exception") {
        const uint32_t want = a.next();
        // A size that would wrap the prefix arithmetic is not a size any throw
        // produced. Answering zero is what the real one cannot do -- it calls
        // std::terminate -- but the guest checks it in exactly one place, the
        // next instruction, and a null there is a fault this side names.
        if (want > GuestMemory::kAddressSpace - kCxaPrefixSize) {
            ret32(cpu, 0);
            return true;
        }
        const uint32_t base = heap_.alloc(kCxaPrefixSize + want);
        if (!base) {
            if (err) *err = "no room in the guest heap for a C++ exception";
            return false;
        }
        memset(memory.host(base), 0, kCxaPrefixSize);
        ret32(cpu, base + kCxaPrefixSize);
        return true;
    }
    }  // and on into case 178
    // And no destructor here, which is not an omission: the only caller is a
    // throw whose constructor did not finish, so there is nothing constructed
    // to take apart. The one that does destroy is __cxa_end_catch.
    case 178: {
    // A dynamic_cast to a reference that fails, and typeid of a null
    // pointer: each throws the standard exception for it, built here the way
    // the guest's own `throw std::bad_cast()` would build it and handed to the
    // same throw.
    if (sym == "___cxa_bad_cast" || sym == "___cxa_bad_typeid") {
        const bool cast = sym == "___cxa_bad_cast";
        const uint32_t base = heap_.alloc(kCxaPrefixSize + 4);
        const uint32_t vtable = objc.cxxRuntimeSymbol(cast ? "__ZTVSt8bad_cast" : "__ZTVSt10bad_typeid");
        const uint32_t tinfo = objc.cxxRuntimeSymbol(cast ? "__ZTISt8bad_cast" : "__ZTISt10bad_typeid");
        if (!base || !vtable || !tinfo) {
            if (err) *err = cast ? "a failed dynamic_cast to a reference, with nothing to throw"
                                 : "typeid of a null pointer, with nothing to throw";
            return false;
        }
        memset(memory.host(base), 0, kCxaPrefixSize);
        const uint32_t obj = base + kCxaPrefixSize;
        memory.write<uint32_t>(obj, vtable + 8);
        cpu.r[0] = obj;
        cpu.r[1] = tinfo;
        cpu.r[2] = interpreter.loaderRef().trapForSymbol(cast ? "__ZNSt8bad_castD1Ev" : "__ZNSt10bad_typeidD1Ev");
        return call("___cxa_throw", interpreter, objc, err);
    }
    if (sym == "___cxa_free_exception") {
        const uint32_t obj = a.next();
        if (obj >= kCxaPrefixSize) heap_.free(obj - kCxaPrefixSize);
        return true;
    }
    }  // and on into case 179
    // Entering a handler, which is where an exception stops being in flight and
    // becomes an object the guest is holding. The pointer it answers with is
    // the one the personality routine adjusted for the type actually caught,
    // and answering zero instead -- which is what this did -- hands every catch
    // block a null to dereference.
    case 179: {
    if (sym == "___cxa_begin_catch" || sym == "___cxa_get_exception_ptr") {
        uint32_t exc = a.next();
        if (!exc || memory.regionEnd(exc) < static_cast<uint64_t>(exc) + 4) {
            ret32(cpu, 0);
            return true;
        }
        // A `catch (...)` in a frame with a C++ personality routine takes an
        // Objective-C exception too -- the catch-all in the table names no
        // type, so the personality above matches it whatever raised it. Such
        // an exception is foreign to the C++ runtime: it has no header in
        // front of it, and the forty-four bytes this would read there are
        // whatever the heap last held.
        //
        // The C++ runtime has an answer for a foreign exception, and it is
        // not a refusal. __cxa_begin_catch records it as the one exception
        // being handled and answers null -- a catch-all has no variable to
        // bind, so nothing reads the answer -- and the handler runs:
        // __cxa_end_catch then deletes it, and __cxa_rethrow sends it on.
        // This used to stop the guest instead, "which this side does not
        // carry across". A guest whose texture loader wraps an Objective-C
        // call in try { } catch (...) { } -- the call raises when a picture
        // is missing from the bundle -- was stopped in the middle of laying
        // out its first view, with the handler that would have carried on one
        // instruction away.
        //
        // Only with nothing else being handled, which is the runtime's own
        // limit: its record of a foreign exception has no link to the one
        // before, and it calls std::terminate rather than lose that one. So
        // a foreign exception caught inside another handler is still named
        // and refused here.
        if (foreignException(memory, exc)) {
            if (!caught_exceptions_.empty()) {
                if (err) *err = "guest caught an Objective-C exception in a C++ "
                                "catch inside another handler, which the C++ "
                                "runtime ends the program for";
                return false;
            }
            if (sym == "___cxa_begin_catch") caught_exceptions_.push_back(exc);
            ret32(cpu, 0);
            return true;
        }
        const uint32_t header = exc - kCxaHeaderSize;
        if (memory.regionEnd(header) < static_cast<uint64_t>(header) + kCxaHeaderSize) {
            if (err) {
                char buf[112];
                snprintf(buf, sizeof buf,
                         "guest caught an exception at %#x with no header in "
                         "front of it", exc);
                *err = buf;
            }
            return false;
        }
        // The look before the leap. A catch of a class type by value has the
        // compiler ask for the pointer, copy-construct its own variable from
        // it, and only then enter the handler properly -- so this half takes no
        // reference and the count is not touched. The address is the same one
        // either way, which is why the two share everything above.
        if (sym == "___cxa_get_exception_ptr") {
            ret32(cpu, memory.read<uint32_t>(header + kCxaAdjustedPtr));
            return true;
        }
        // A handler count that went negative is a rethrow being caught again,
        // and counting it back up is what tells __cxa_end_catch it is holding
        // the last reference.
        const int32_t count =
            static_cast<int32_t>(memory.read<uint32_t>(header + kCxaHandlerCount));
        memory.write<uint32_t>(header + kCxaHandlerCount,
                            static_cast<uint32_t>(count < 0 ? -count + 1 : count + 1));
        caught_exceptions_.push_back(exc);
        ret32(cpu, memory.read<uint32_t>(header + kCxaAdjustedPtr));
        return true;
    }
    }  // and on into case 180
    // What the guest is inside a handler for, which is the innermost of the
    // stack __cxa_begin_catch keeps. Zero when there is none, which is what a
    // real one answers too: std::current_exception() calls this and turns a
    // null into an empty exception_ptr.
    case 180: {
    if (sym == "___cxa_current_exception_type") {
        uint32_t type = 0;
        // A foreign exception has no type the C++ runtime can name, and the
        // answer for one is null, as for none.
        if (!caught_exceptions_.empty() &&
            !foreignException(memory, caught_exceptions_.back())) {
            const uint32_t at = caught_exceptions_.back() - kCxaHeaderSize +
                                kCxaExceptionType;
            if (memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4)
                type = memory.read<uint32_t>(at);
        }
        ret32(cpu, type);
        return true;
    }
    }  // and on into case 181
    // Leaving one. The count comes back down, and the last handler out is where
    // the exception stops existing: its destructor runs and the allocation goes
    // back to the heap.
    //
    // That destruction used to be left undone, on the grounds that the object
    // belonged to a runtime this side was only standing in for. It belongs to
    // this side now -- __cxa_allocate_exception above made it -- and the
    // destructor is guest code, which is a thing this file calls routinely: the
    // personality routine and _Unwind_DeleteException both do. Leaving it out
    // was a leak of one exception per catch, which does not matter for an app
    // that throws once at startup and does for one that throws per failed
    // request.
    case 181: {
    if (sym == "___cxa_end_catch") {
        if (!caught_exceptions_.empty()) {
            const uint32_t exc = caught_exceptions_.back();
            caught_exceptions_.pop_back();
            // A foreign exception has no handler count to bring down: leaving
            // its handler is the end of it, _Unwind_DeleteException in the
            // runtime's own code. Here that is giving the wrapper back, as
            // objc_end_catch does -- unless an @catch further in is holding
            // the same one.
            if (foreignException(memory, exc)) {
                if (std::find(objc_exceptions_.begin(), objc_exceptions_.end(), exc) ==
                    objc_exceptions_.end()) {
                    heap_.free(exc);
                }
                ret32(cpu, 0);
                return true;
            }
            const uint32_t header = exc - kCxaHeaderSize;
            const uint32_t count_at = header + kCxaHandlerCount;
            // The whole header, not just the word about to be written: the
            // destructor comes out of it four bytes in, and a span that reaches
            // across the end of a region is only mapped where it was asked
            // about.
            if (exc >= kCxaHeaderSize &&
                memory.regionEnd(header) >= static_cast<uint64_t>(header) + kCxaHeaderSize) {
                const int32_t count =
                    static_cast<int32_t>(memory.read<uint32_t>(count_at));
                // A negative count is a rethrow in flight: the exception is
                // still going somewhere and the handler that is leaving is not
                // the one that decides. Counting towards zero from below leaves
                // it alive, which is the whole point of the sign.
                const int32_t now = count < 0 ? count + 1 : count - 1;
                memory.write<uint32_t>(count_at, static_cast<uint32_t>(now));
                // An exception an exception_ptr still holds outlives the
                // handler; the last exception_ptr destroys it instead.
                if (count > 0 && now == 0 &&
                    !exception_ptr_refs_.count(exc + kUnwindExcSize)) {
                    const uint32_t obj = exc + kUnwindExcSize;
                    const uint32_t dtor = memory.read<uint32_t>(header + kCxaDestructor);
                    if (dtor) {
                        std::string why;
                        if (!objc.callGuestPointer(dtor, {obj}, {}, nullptr, &why)) {
                            if (err)
                                *err = "guest exception destructor did not run: " +
                                       why;
                            return false;
                        }
                    }
                    heap_.free(header);
                }
            }
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 182
    // What runs when an exception leaves a function that promised it would not
    // -- `void f() throw(A)` and something else comes out.
    //
    // Refused, and it cannot be reached: the only caller is a personality
    // routine that has read a negative filter out of an action record, and the
    // one above answers a negative filter by refusing first, in the frame that
    // has it, with the frame named. Nine apps import this and not one of them
    // has an exception specification anywhere a throw can reach -- it is the
    // same shape as the personality routines below, a symbol the linker kept
    // because a table names it. Written down so that the day one is reached,
    // the refusal is at the entry point rather than in the middle of a table
    // read.
    case 182: {
    if (sym == "___cxa_call_unexpected") {
        if (err) *err = "guest broke an exception specification, which nothing "
                        "here implements";
        return false;
    }
    }  // and on into case 183
    // The Objective-C pair, which the modern runtime's @catch is written in.
    //
    // Refused rather than answered, because there is no arrangement in which
    // one of these is reached honestly: an ObjC exception arrives at a landing
    // pad only by having been raised through this same unwinder, and
    // _objc_exception_throw is refused where it lands -- see the ObjC bridge,
    // which stops the thread and names what the guest was complaining about.
    // Answering zero, as this did, hands the @catch body a nil exception and
    // lets the app carry on as though it had caught something.
    // Entering and leaving an Objective-C @catch. The pair is libobjc's, and
    // the exception it is handed is the one this side wrapped the guest's
    // object in when it raised.
    case 183: {
    if (sym == "_objc_begin_catch") {
        const uint32_t exc = a.next();
        if (!exc || memory.regionEnd(exc) < static_cast<uint64_t>(exc) + kObjcExcSize) {
            if (err) *err = "guest began an Objective-C @catch on something "
                            "that is not an exception this side raised";
            return false;
        }
        objc_exceptions_.push_back(exc);
        ret32(cpu, memory.read<uint32_t>(exc + kObjcExcObject));
        return true;
    }
    }  // and on into case 184
    case 184: {
    if (sym == "_objc_end_catch") {
        // Leaving the handler is where the exception stops existing. A rethrow
        // from inside it has already taken a reference by pushing the same
        // address again, so only the last one out frees it.
        if (objc_exceptions_.empty()) {
            if (err) *err = "guest left an Objective-C @catch it never entered";
            return false;
        }
        const uint32_t exc = objc_exceptions_.back();
        objc_exceptions_.pop_back();
        if (std::find(objc_exceptions_.begin(), objc_exceptions_.end(), exc) ==
            objc_exceptions_.end()) {
            heap_.free(exc);
        }
        return true;
    }
    }  // and on into case 185
    // The personality routines themselves, for the guests that import one
    // rather than carrying their own.
    //
    // Refused, and deliberately. Standing in for one means parsing the guest's
    // exception tables here and matching the thrown type against each catch by
    // walking the guest's own type_info graph -- and every app in the census
    // that imports a personality routine imports no way of raising anything at
    // all: the five of them have neither __cxa_throw
    // nor _Unwind_SjLj_RaiseException, so their landing pads are unreachable
    // code that the linker kept because the tables name it -- which is what
    // check_unwinder in the tests pins, so that the day an app arrives with
    // both, the refusal is known to have started mattering. An implementation
    // here would be a few hundred lines nothing could ever run, and the first
    // app that did reach it would be the first thing to test it.
    //
    // The symbols still have to bind -- they are stored into every unwind frame
    // those apps register -- and they do; this is only what happens if one is
    // ever called.
    //
    // libgcc's C personality is the same question about the same table. C
    // compiled with -fexceptions registers frames for its cleanup attributes,
    // and their call sites carry no action at all; sjljPersonality already
    // answers those -- nothing in the search phase, the landing pad in the
    // cleanup phase -- which is the whole of what __gcc_personality_sj0 does.
    // Twelve apps' frames name it.
    case 185: {
    if (sym == "___gxx_personality_sj0" || sym == "___gxx_personality_v0" ||
        sym == "___objc_personality_v0" || sym == "___gcc_personality_sj0" ||
        sym == "___gcc_personality_v0") {
        // Reached only by a guest calling one directly, which nothing does:
        // the driver above recognises this side's trap in a frame's
        // personality slot and answers out of sjljPersonality without going
        // through the import at all. Left as a refusal so that a guest which
        // somehow calls one is told, rather than being handed a zero.
        if (err)
            *err = "guest called " + sym.str() +
                   " directly, which is not how a personality routine is run";
        return false;
    }
    }  // and on into case 186
    // The plain C pair, which is a different thing from the unwinder's frames
    // above: no list, no personality routine, just the guest's own registers
    // put back where they were.
    //
    // The buffer is the guest's, and its contents are nobody's business but
    // this pair's -- a jmp_buf is opaque on a real device too -- so the layout
    // below is chosen rather than copied. What it may not do is outgrow what
    // the guest set aside: armv7's _JBLEN is 28 words, and this uses 27 of
    // them. That is also why the callee-saved registers go in as themselves,
    // in a run: Unity's collector is Boehm, its first move on every collection
    // is to setjmp a buffer on its own stack precisely so that the registers
    // become scannable memory, and a buffer that merely encoded them would
    // hide every root a register was holding.
    case 186: {
    if (sym == "_setjmp" || sym == "__setjmp" || sym == "_sigsetjmp") {
        uint32_t env = a.next();
        range(env, kJmpBufSize);
        if (overflow) return bail("setjmp");
        for (int i = 0; i < 5; ++i) memory.write<uint32_t>(env + i * 4, cpu.r[4 + i]);  // r4-r8
        memory.write<uint32_t>(env + kJmpBufR10, cpu.r[10]);
        memory.write<uint32_t>(env + kJmpBufR10 + 4, cpu.r[11]);
        memory.write<uint32_t>(env + kJmpBufSp, cpu.sp());
        memory.write<uint32_t>(env + kJmpBufLr, cpu.lr());
        for (int i = 0; i < 8; ++i) {
            uint64_t v = cpu.d[8 + i];
            memory.write<uint32_t>(env + kJmpBufVfp + i * 8, static_cast<uint32_t>(v));
            memory.write<uint32_t>(env + kJmpBufVfp + i * 8 + 4,
                                static_cast<uint32_t>(v >> 32));
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 187
    case 187: {
    // The return from a guest signal handler; see ObjCBridge::deliverGuestSignal.
    if (sym == "__ios32_sigreturn") {
        const uint32_t to = ObjCBridge::returnFromGuestSignal(cpu, memory);
        if (!to) {
            if (err) *err = "the guest's signal handler returned without moving the pc";
            return false;
        }
        // Where the context says, in the set its CPSR names: what follows an
        // instruction the processor refused may be code nobody has lowered
        // yet, which is lowered where the guest arrives, in that set.
        interpreter.enterByPointer(to);
        resume_ = to & ~1u;
        return true;
    }
    // And from the handler of one the guest sent itself; see
    // ObjCBridge::raiseAtTheGuest.
    if (sym == "__ios32_raised") {
        if (objc.raisedSignalReturned(interpreter, err) == ObjCBridge::Raised::Ends) return false;
        resume_ = cpu.pc();
        return true;
    }
    if (sym == "_longjmp" || sym == "__longjmp" || sym == "_siglongjmp") {
        uint32_t env = a.next();
        uint32_t value = a.next();
        range(env, kJmpBufSize);
        if (overflow) return bail("longjmp");
        // Named before anything is restored. A buffer that was never set holds
        // whatever the guest's stack held, and following it would send the
        // interpreter to an address with no relation to any code -- which
        // arrives much later as a fault with nothing to connect it to here.
        // Without a mark of this side's own in the buffer, the test is what
        // the jump needs: a stack that is there and somewhere to return to.
        const uint32_t to_sp = memory.read<uint32_t>(env + kJmpBufSp);
        const uint32_t to_lr = memory.read<uint32_t>(env + kJmpBufLr);
        if (to_sp < 0x1000 || !memory.isMapped(to_sp - 4) || to_lr < 0x1000) {
            if (err) *err = "guest longjmp through a buffer no setjmp filled in";
            return false;
        }
        for (int i = 0; i < 5; ++i) cpu.r[4 + i] = memory.read<uint32_t>(env + i * 4);
        cpu.r[10] = memory.read<uint32_t>(env + kJmpBufR10);
        cpu.r[11] = memory.read<uint32_t>(env + kJmpBufR10 + 4);
        cpu.sp() = to_sp;
        cpu.lr() = to_lr;
        for (int i = 0; i < 8; ++i) {
            cpu.d[8 + i] =
                memory.read<uint32_t>(env + kJmpBufVfp + i * 8) |
                (static_cast<uint64_t>(
                     memory.read<uint32_t>(env + kJmpBufVfp + i * 8 + 4))
                 << 32);
        }
        // A longjmp asking for zero has to arrive as one all the same, or the
        // setjmp it lands on cannot be told from the call that filled the
        // buffer in the first place.
        ret32(cpu, value ? value : 1);
        resume_ = cpu.lr() & ~1u;
        interpreter.enterWhereAFrameSaid(cpu.lr());
        // And out of a signal handler, if that is where this came from. See
        // ObjCBridge::deliverGuestSignal: a handler is entered with a return
        // address of nought, so this is the only way it ends.
        ObjCBridge::leaveGuestSignalHandler();
        ObjCBridge::leaveRaisedSignals(to_sp);
        return true;
    }
    }  // and on into case 188

    // ---- files. A host FILE* cannot be handed to the guest, so open files get
    // small integer handles instead.
    case 188: {
    if (sym == "_fopen") {
        std::string path = gstr(a.next());
        std::string mode = gstr(a.next());
        // The system volume rather than the developer's Mac; see
        // guestSystemPath. Applied here as well as at the existence tests so
        // that a guest which asks and then opens is told the same thing twice.
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        FILE* f = ::fopen(path.c_str(), mode.c_str());
        // Taken before the line below can change it, and handed on: a failed
        // open that leaves the guest's errno as it was is a different answer.
        // A guest may open with `while (!(f = fopen(...)) && errno == 0)` --
        // ENOENT is "not there", 0 is "try again" -- and an untouched 0 keeps
        // it opening a file that is not there for good.
        const int open_errno = errno;
        // Forty is enough to see a launch and few enough not to drown one. It
        // is not enough to see anything a guest does later, and the watch is
        // exactly the request to see that: a camera-tracking engine can
        // open its configuration eighty seconds in, long after Mono's own
        // probing has spent the forty, and whether that open succeeds is the
        // whole question about it.
        // An open that failed is said past the forty as well, forty times of
        // its own. A guest that reopens its log for every line it writes
        // spends the forty on opens that worked, and the one that did not --
        // the file whose absence it then never recovers from -- is the line
        // worth having.
        if (!f && fopen_reports_ >= 40 && fopen_failures_said_ < 40 && !errnoWatchOn()) {
            ++fopen_failures_said_;
            NSLog(@"ios32: fopen(\"%s\", \"%s\") -> FAILED", path.c_str(), mode.c_str());
        }
        if (fopen_reports_ < 40 || errnoWatchOn()) {
            ++fopen_reports_;
            NSLog(@"ios32: fopen(\"%s\", \"%s\") -> %s", path.c_str(), mode.c_str(),
                  f ? "ok" : "FAILED");
        }
        if (!f) return failWith(open_errno, 0);
        const uint32_t made = addFile(f);
        if (!made) {
            ::fclose(f);
            return failWith(EMFILE, 0);
        }
        ret32(cpu, made);
        return true;
    }
    }  // and on into case 189
    // The same file arrived at from the descriptor side. A runtime that opens
    // its own files works in descriptors and then wants a stream over one, or
    // the other way about; both directions end up in the same table.
    case 189: {
    // A stream over the guest's own four functions. The host's funopen makes
    // the FILE*, and each of its callbacks enters the guest's through a guest
    // buffer for the bytes: (cookie, buf, n) for read and write, (cookie,
    // offset, whence) for seek -- the offset a 64-bit fpos_t in two words --
    // and (cookie) for close. Guests read compressed archives
    // through one.
    if (sym == "_funopen") {
        funopens_.push_back({this, &objc, a.next(), a.next(), a.next(), a.next(), a.next()});
        GuestFunopen* rec = &funopens_.back();
        auto readfn = +[](void* c, char* buf, int n) -> int {
            auto* r = static_cast<GuestFunopen*>(c);
            if (!r->readfn || n <= 0) return -1;
            GuestMemory& gm = *r->self->heap_.memory();
            const uint32_t g = r->self->heap_.alloc(static_cast<uint32_t>(n));
            if (!g) return -1;
            uint64_t got = 0;
            std::string why;
            const bool ran = r->objc->callGuestPointer(r->readfn, {r->cookie, g, static_cast<uint32_t>(n)},
                                                       {}, &got, &why);
            const int32_t k = ran ? static_cast<int32_t>(got) : -1;
            if (k > 0) memcpy(buf, gm.host(g), static_cast<size_t>(std::min(k, n)));
            r->self->heap_.free(g);
            return k;
        };
        auto writefn = +[](void* c, const char* buf, int n) -> int {
            auto* r = static_cast<GuestFunopen*>(c);
            if (!r->writefn || n <= 0) return -1;
            GuestMemory& gm = *r->self->heap_.memory();
            const uint32_t g = r->self->heap_.alloc(static_cast<uint32_t>(n));
            if (!g) return -1;
            memcpy(gm.host(g), buf, static_cast<size_t>(n));
            uint64_t got = 0;
            std::string why;
            const bool ran = r->objc->callGuestPointer(r->writefn, {r->cookie, g, static_cast<uint32_t>(n)},
                                                       {}, &got, &why);
            r->self->heap_.free(g);
            return ran ? static_cast<int32_t>(got) : -1;
        };
        auto seekfn = +[](void* c, fpos_t off, int whence) -> fpos_t {
            auto* r = static_cast<GuestFunopen*>(c);
            if (!r->seekfn) return -1;
            const uint64_t o = static_cast<uint64_t>(off);
            uint64_t got = 0;
            std::string why;
            if (!r->objc->callGuestPointer(r->seekfn, {r->cookie, static_cast<uint32_t>(o),
                                                       static_cast<uint32_t>(o >> 32),
                                                       static_cast<uint32_t>(whence)},
                                           {}, &got, &why))
                return -1;
            return static_cast<fpos_t>(got);
        };
        auto closefn = +[](void* c) -> int {
            auto* r = static_cast<GuestFunopen*>(c);
            if (!r->closefn) return 0;
            uint64_t got = 0;
            std::string why;
            if (!r->objc->callGuestPointer(r->closefn, {r->cookie}, {}, &got, &why)) return -1;
            return static_cast<int32_t>(got);
        };
        FILE* f = ::funopen(rec, rec->readfn ? readfn : nullptr, rec->writefn ? writefn : nullptr,
                            rec->seekfn ? seekfn : nullptr, closefn);
        if (!f) return failWith(errno, 0);
        const uint32_t made = addFile(f);
        if (!made) {
            ::fclose(f);
            return failWith(EMFILE, 0);
        }
        ret32(cpu, made);
        return true;
    }
    // A stream on a file nobody else can name, gone when it is closed.
    if (sym == "_tmpfile") {
        FILE* f = ::tmpfile();
        if (!f) return failWith(errno, 0);
        const uint32_t made = addFile(f);
        if (!made) {
            ::fclose(f);
            return failWith(EMFILE, 0);
        }
        ret32(cpu, made);
        return true;
    }
    if (sym == "_fdopen") {
        uint32_t fd = a.next();
        std::string mode = gstr(a.next());
        FILE* f = ::fdopen(static_cast<int>(fd), mode.c_str());
        if (!f) return failWith(errno, 0);
        const uint32_t made = addFile(f);
        if (!made) {
            ::fclose(f);
            return failWith(EMFILE, 0);
        }
        ret32(cpu, made);
        return true;
    }
    }  // and on into case 190
    case 190: {
    if (sym == "_fclose" || sym == "_fread" || sym == "_fwrite" ||
        sym == "_fseek" || sym == "_ftell" || sym == "_fgetc" ||
        sym == "_ferror" || sym == "_clearerr" || sym == "_fflush" ||
        sym == "_fileno" || sym == "_feof" || sym == "_getc" ||
        sym == "_rewind" || sym == "_fgets" || sym == "_ungetc" ||
        sym == "_setvbuf" || sym == "_setbuf" || sym == "_fseeko" ||
        sym == "_ftello" || sym == "_freopen" || sym == "_fscanf" ||
        sym == "_fgetpos" || sym == "_fsetpos") {
        // The handle argument is first for everything except fread/fwrite and
        // freopen.
        auto handle = [&](uint32_t h) -> FILE* {
            const uint32_t i = fileIndex(h);
            return i < files_.size() ? files_[i] : nullptr;
        };
        // A stream pointed at another file, keeping the handle the guest is
        // holding. That is the whole reason a caller uses it -- everything
        // that has the old handle goes on working -- so the slot is reused
        // rather than a new one taken.
        //
        // Not the three the process started with. freopen("log.txt", "w",
        // stderr) is the idiom this call exists for, and here stderr is the
        // launcher's: everything the host logged afterwards would go into the
        // guest's file. Same reason fclose refuses them.
        if (sym == "_freopen") {
            std::string path = gstr(a.next());
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
            std::string mode = gstr(a.next());
            uint32_t stream = a.next();
            if (fileIndex(stream) < kStandardStreams) {
                ret32(cpu, 0);
                return true;
            }
            FILE* f = handle(stream);
            if (!f) { ret32(cpu, 0); return true; }
            int fd = ::fileno(f);
            if (fd >= 0) fds_.erase(static_cast<uint32_t>(fd));
            FILE* now = ::freopen(path.c_str(), mode.c_str(), f);
            files_[fileIndex(stream)] = now;
            // The same slot, with the descriptor the stream has now.
            const int now_fd = now ? ::fileno(now) : -1;
            if (now_fd >= 0) fds_.insert(static_cast<uint32_t>(now_fd));
            writeFileSlot(fileIndex(stream), now_fd);
            if (!now) return failWith(errno, 0);
            ret32(cpu, stream);
            return true;
        }
        if (sym == "_fread" || sym == "_fwrite") {
            uint32_t buf = a.next(), size = a.next(), count = a.next();
            FILE* f = handle(a.next());
            uint64_t total = static_cast<uint64_t>(size) * count;
            uint8_t* p = range(buf, total);
            // fread writes only what it reads: a count past the end of the
            // stream is answered with the bytes that are there, and the buffer
            // past them is never touched. So where the whole count does not
            // fit in guest memory, what fits is read, and the call is refused
            // only if the stream had more than that. A guest can read the
            // last entry of a resource pack with a length taken one word past
            // the end of its offset table -- a negative number on one run, a
            // heap pointer on the next -- and the device's fread hands it the
            // bytes the file has left. Refused, a screen whose strings are
            // that last entry failed every frame.
            uint64_t room = total;
            if (overflow && sym == "_fread" && f && size) {
                const uint32_t end = memory.regionEnd(buf);
                room = end > buf ? end - buf : 0;
                overflow = false;
                p = range(buf, room);
            }
            if (overflow) return bail(sym.c_str());
            if (!f) { ret32(cpu, 0); return true; }
            // What came back as well as what was asked for: FMOD turns a single
            // short read into FMOD_ERR_FILE_EOF for the whole sound
            // (FMOD_OS_File_Read consults feof after every read), so "asked for
            // 2048, got 1919, eof now 1" is the line that separates a file
            // layer answering wrongly from a decoder that stopped on its own.
            long at = 0;
            const bool report = sym == "_fread" && freads_ < fileWatchBudget();
            if (report) at = ::ftell(f);
            if (sym == "_fread") {
                ++freads_;
                fread_bytes_ += room;
            }
            size_t got = 0;
            if (room < total) {
                const size_t bytes = room ? ::fread(p, 1, room, f) : 0;
                // More in the stream than the guest has memory for: the
                // device's fread would fault on the first byte past `room`.
                const int more = bytes == room ? ::fgetc(f) : EOF;
                if (more != EOF) {
                    ::ungetc(more, f);
                    overflow = true;
                    bad_addr = buf;
                    bad_len = total;
                    return bail(sym.c_str());
                }
                got = bytes / size;
            } else if (sym == "_fwrite") {
                got = ::fwrite(p, size, count, f);
            } else {
                // From a pipe, with the turn lent while its writer is waited
                // for; see readStreamLent. A read of nothing waits for nobody.
                std::vector<uint8_t> taken;
                const int lent = !total ? 0 : readStreamLent(
                    f, [&](const char*, size_t have) { return have >= total; },
                    [&] {
                        taken.resize(total);
                        got = ::fread(taken.data(), size, count, f);
                    });
                if (lent > 0 && got) memcpy(p, taken.data(), got * size);
                else if (lent == 0) got = ::fread(p, size, count, f);
                else if (lent < 0) setErrno(memory, EINTR);
            }
            // The first reads of a file say whether a load is under way or
            // has stopped before it started; after that they are noise.
            if (report)
                NSLog(@"ios32: fread #%llu %llu bytes at %ld -> %zu, eof %d",
                      (unsigned long long)freads_, (unsigned long long)total, at,
                      got, ::feof(f));
            ret32(cpu, static_cast<uint32_t>(got));
            return true;
        }
        // fgets names its stream third and ungetc second; everything left
        // names it first.
        uint32_t gets_buf = 0, gets_room = 0, unget = 0;
        if (sym == "_fgets") {
            gets_buf = a.next();
            gets_room = a.next();
        } else if (sym == "_ungetc") {
            unget = a.next();
        }
        uint32_t stream = a.next();
        FILE* f = handle(stream);
        // A handle this side never issued -- most often the null a failed
        // fopen answered, read anyway. A device faults inside libc there;
        // here it is a stream with nothing left in it and an error on it:
        // what answers a character, a count or a status says EOF (-1), what
        // answers a pointer says NULL, feof and ferror say yes, and errno is
        // EBADF. Never 0 for a character. 0 is a character, and a guest that
        // reads a line until EOF or '\n' is then handed NULs for as long as
        // it runs. fflush(NULL) is not one of these: it names every stream,
        // and succeeds.
        //
        // IOS32_UNISSUED_STREAM_EOF=0 answers as before: -1 from the calls
        // that tell a position or scan, 0 from every other.
        if (!f) {
            static const bool at_end = [] {
                const char* v = getenv("IOS32_UNISSUED_STREAM_EOF");
                return !(v && v[0] == '0' && !v[1]);
            }();
            if (!at_end) {
                const bool minus_one = sym == "_ftell" || sym == "_ftello" ||
                                       sym == "_fgetpos" || sym == "_fsetpos" ||
                                       sym == "_fscanf";
                ret32(cpu, minus_one ? UINT32_MAX : 0);
                return true;
            }
            if (sym == "_fflush" && !stream) { ret32(cpu, 0); return true; }
            if (unissued_stream_reports_ < 8) {
                ++unissued_stream_reports_;
                NSLog(@"ios32: %s on a stream this side never issued (%#x), answered as "
                      @"a stream at its end", sym.c_str() + 1, stream);
            }
            setErrno(memory, EBADF);
            if (sym == "_rewind" || sym == "_clearerr" || sym == "_setbuf") return true;
            if (sym == "_fgets") { ret32(cpu, 0); return true; }
            if (sym == "_feof" || sym == "_ferror") { ret32(cpu, 1); return true; }
            if (sym == "_ftello") { ret64(cpu, UINT64_MAX); return true; }
            ret32(cpu, UINT32_MAX);
            return true;
        }
        if (sym == "_fclose") {
            // Except for the three the process started with. A guest that
            // closes stderr closes the launcher's own, and everything the host
            // logs after that goes nowhere; the real one would be closing a
            // stream of its own process, which this is not.
            if (fileIndex(stream) < kStandardStreams) {
                ret32(cpu, 0);
                return true;
            }
            // The slot is emptied and the descriptor behind it forgotten, both
            // before the close rather than after. A slot left pointing at a
            // freed FILE* is one closeOpenFiles would close a second time, and
            // a number left in fds_ after stdio has given it back is a number
            // the host is free to hand to something else -- the launcher's own
            // log, say -- which that sweep would then close out from under it.
            files_[fileIndex(stream)] = nullptr;
            writeFileSlot(fileIndex(stream), -1);
            int fd = ::fileno(f);
            if (fd >= 0) fds_.erase(static_cast<uint32_t>(fd));
            ret32(cpu, static_cast<uint32_t>(::fclose(f)));
            return true;
        }
        if (sym == "_fseek" || sym == "_fseeko") {
            // fseeko's offset is eight bytes; fseek's is one word.
            long off = sym == "_fseek" ? static_cast<int32_t>(a.next())
                                       : static_cast<long>(static_cast<int64_t>(a.next64()));
            int whence = static_cast<int32_t>(a.next());
            int r = ::fseek(f, off, whence);
            // Under IOS32_FILEWATCH, beside the reads: a streamer that has run
            // its file to the end and never seeks back reads at EOF forever,
            // and the seek is the half of that pair the read log cannot show.
            if (fseeks_ < fileWatchBudget())
                NSLog(@"ios32: fseek #%llu to %ld whence %d -> %d, now %ld",
                      (unsigned long long)++fseeks_, off, whence, r, ::ftell(f));
            ret32(cpu, static_cast<uint32_t>(r));
            return true;
        }
        if (sym == "_ftell") { ret32(cpu, static_cast<uint32_t>(::ftell(f))); return true; }
        if (sym == "_ftello") { ret64(cpu, static_cast<uint64_t>(::ftello(f))); return true; }
        // fpos_t is an off_t on both sides -- eight bytes either way -- so
        // unlike almost everything else here it crosses as itself.
        if (sym == "_fgetpos" || sym == "_fsetpos") {
            uint32_t pos = a.next();
            if (!pos || !range(pos, 8)) return bail(sym.c_str());
            if (sym == "_fgetpos") {
                fpos_t where = 0;
                if (::fgetpos(f, &where) != 0) {
                    setErrno(memory, errno);
                    ret32(cpu, UINT32_MAX);
                    return true;
                }
                memory.write<uint64_t>(pos, static_cast<uint64_t>(where));
            } else {
                fpos_t where = static_cast<fpos_t>(memory.read<uint64_t>(pos));
                if (::fsetpos(f, &where) != 0) {
                    setErrno(memory, errno);
                    ret32(cpu, UINT32_MAX);
                    return true;
                }
            }
            ret32(cpu, 0);
            return true;
        }
        // scanf over a stream, which is scanf over a string plus the one thing
        // a string does not have: a place to leave the stream standing.
        //
        // A chunk is read, scanned, and the stream put back to the first
        // character the format did not take -- which is what makes a second
        // fscanf carry on where this one stopped. The chunk grows and the scan
        // is done again whenever it was consumed to the very end without the
        // file ending there, because that is the one case where a conversion
        // could have been cut in half by the chunk boundary rather than by the
        // input; the arguments are captured on first use and replayed, so
        // scanning twice does not read the guest's argument list twice.
        //
        // A stream that cannot be seeked cannot be put back, and there is no
        // honest way to do this over one: it answers end-of-input rather than
        // consuming bytes it cannot return.
        if (sym == "_fscanf") {
            std::string fmt = gstr(a.next());
            const long start = ::ftell(f);
            if (start < 0) { ret32(cpu, UINT32_MAX); return true; }
            std::vector<uint32_t> words;
            size_t wi = 0;
            auto replay = [&]() -> uint32_t {
                if (wi == words.size()) words.push_back(a.next());
                return words[wi++];
            };
            constexpr size_t kScanMax = 1u << 20;
            for (size_t cap = 4096;; cap *= 2) {
                std::string in(cap, '\0');
                ::fseek(f, start, SEEK_SET);
                const size_t got = ::fread(in.data(), 1, cap, f);
                in.resize(got);
                wi = 0;
                size_t used = 0;
                const int n = scanGuest(memory, in, fmt, replay, &used, flushesToZero(cpu));
                if (used >= got && got == cap && cap < kScanMax) continue;
                ::fseek(f, start + static_cast<long>(used), SEEK_SET);
                // Leaving the stream where the format stopped also clears the
                // end-of-file indicator, because fseek always does -- and a
                // caller whose loop is `while (!feof(f))` then never leaves
                // it.
                //
                // A short read means the file ended inside this chunk, so when
                // the scan reached that end too the stream is standing at it:
                // one read there sets the indicator and consumes nothing.
                if (got < cap && used >= got) (void)::fgetc(f);
                ret32(cpu, static_cast<uint32_t>(n));
                return true;
            }
        }
        if (sym == "_rewind") { ::rewind(f); return true; }
        if (sym == "_feof") { ret32(cpu, static_cast<uint32_t>(::feof(f))); return true; }
        // The descriptor behind a stream is the host's own, and once it has
        // been handed over the guest may read and write through it directly --
        // so it joins the set of descriptors this will act on.
        if (sym == "_fileno") {
            int fd = ::fileno(f);
            if (fd >= 0) fds_.insert(static_cast<uint32_t>(fd));
            ret32(cpu, static_cast<uint32_t>(fd));
            return true;
        }
        // Buffering is the host's business either way, and a guest buffer
        // handed to the host's stdio would be one it goes on writing into
        // behind the guest's back.
        if (sym == "_setvbuf" || sym == "_setbuf") { ret32(cpu, 0); return true; }
        if (sym == "_ungetc") {
            ret32(cpu, static_cast<uint32_t>(::ungetc(static_cast<int32_t>(unget), f)));
            return true;
        }
        if (sym == "_fgets") {
            uint8_t* p = range(gets_buf, gets_room);
            if (overflow) return bail(sym.c_str());
            // A line from a pipe is waited for with the turn lent and copied
            // in afterwards; see readStreamLent. Room for the terminator
            // alone is a line of nothing, which fgets answers without
            // reading.
            std::vector<char> line;
            char* got = nullptr;
            const int lent = gets_room < 2 ? 0 : readStreamLent(
                f,
                [&](const char* have, size_t n) {
                    return n + 1 >= gets_room || memchr(have, '\n', n) != nullptr;
                },
                [&] {
                    line.assign(gets_room > 0 ? gets_room : 1, '\0');
                    got = ::fgets(line.data(), static_cast<int>(gets_room), f);
                });
            if (lent > 0) {
                if (got) memcpy(p, line.data(), strlen(line.data()) + 1);
            } else if (lent == 0) {
                got = ::fgets(reinterpret_cast<char*>(p), static_cast<int>(gets_room), f);
            } else {
                setErrno(memory, EINTR);
            }
            ret32(cpu, got ? gets_buf : 0);
            return true;
        }
        if (sym == "_fgetc" || sym == "_getc") {
            int c = EOF;
            const int lent = readStreamLent(
                f, [](const char*, size_t) { return true; }, [&] { c = ::fgetc(f); });
            if (lent == 0) c = ::fgetc(f);
            else if (lent < 0) setErrno(memory, EINTR);
            ret32(cpu, static_cast<uint32_t>(c));
            return true;
        }
        if (sym == "_ferror") { ret32(cpu, static_cast<uint32_t>(::ferror(f))); return true; }
        if (sym == "_clearerr") { ::clearerr(f); return true; }
        ret32(cpu, static_cast<uint32_t>(::fflush(f)));
        return true;
    }
    }  // and on into case 191

    // A guest holding a stream against its own other threads -- flockfile,
    // funlockfile and ftrylockfile -- is the ObjC bridge's: each is the guest
    // mutex keyed by the stream's handle (see kCxxSync), and every stdio call
    // here that names a stream takes that lock for its length once the guest
    // has taken one itself (see takeStreamLock). This answered flockfile with
    // nothing, which was enough while the guest's threads took turns on one
    // context. libswiftCore's print path takes one around each line it
    // writes.
    case 191: {
    }  // and on into case 192
    // A whole line, into a buffer the callee finds and the caller then owns.
    //
    // Built a character at a time rather than through the host's getline,
    // because what the host's would hand back is a host allocation: the guest
    // frees this pointer with its own free(), which is GuestHeap's, and a
    // block that came from anywhere else is a stray free at best. So the
    // buffer comes from the guest heap and grows there, and *linep and
    // *linecapp are left holding exactly what the guest may pass in again on
    // the next call -- which is the whole convention: getline reuses the
    // buffer it is given and only reallocates when the line does not fit.
    //
    // getdelim is the same call with the terminator named; getline is defined
    // as it with '\n'. libswiftCore imports getline.
    case 192: {
    // fgetln: the next line, newline and all and with no terminator, in a
    // buffer of the stream's that the next call reuses -- one cell per stream
    // here, grown as a line needs. Config readers use it.
    if (sym == "_fgetln") {
        const uint32_t handle = a.next(), lenp = a.next();
        FILE* f = stream(handle);
        std::string line;
        auto whole = [&] {
            int c;
            while ((c = ::getc(f)) != EOF) {
                line.push_back(static_cast<char>(c));
                if (c == '\n') break;
            }
        };
        // See readStreamLent: a line of a pipe's is waited for outside.
        if (f && readStreamLent(
                     f, [](const char* have, size_t n) { return memchr(have, '\n', n) != nullptr; },
                     whole) == 0)
            whole();
        if (line.empty()) {
            ret32(cpu, 0);
            return true;
        }
        uint32_t& cellv = libc_text_cells_["fgetln " + std::to_string(handle)];
        uint32_t& capv = libc_text_cells_["fgetln cap " + std::to_string(handle)];
        if (!cellv || capv < line.size()) {
            const uint32_t grown = heap_.realloc(cellv, static_cast<uint32_t>(line.size()));
            if (!grown) {
                ret32(cpu, 0);
                return true;
            }
            cellv = grown;
            capv = static_cast<uint32_t>(line.size());
        }
        memory.writeBytes(cellv, line.data(), line.size());
        if (lenp && range(lenp, 4)) memory.write<uint32_t>(lenp, static_cast<uint32_t>(line.size()));
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_getline" || sym == "_getdelim") {
        const bool delim = sym == "_getdelim";
        uint32_t linep = a.next(), capp = a.next();
        int stop = delim ? static_cast<int32_t>(a.next()) : '\n';
        FILE* f = stream(a.next());
        if (!f || !linep || !capp || !range(linep, 4) || !range(capp, 4)) {
            ret32(cpu, UINT32_MAX);
            return true;
        }
        std::string line;
        auto whole = [&] {
            int c;
            while ((c = ::getc(f)) != EOF) {
                line.push_back(static_cast<char>(c));
                if (c == stop) break;
            }
        };
        // See readStreamLent: a line of a pipe's is waited for outside.
        if (readStreamLent(
                f, [&](const char* have, size_t n) { return memchr(have, stop, n) != nullptr; },
                whole) == 0)
            whole();
        // End of input with nothing read is -1 and the buffer untouched, which
        // is how a caller's loop ends.
        if (line.empty()) {
            ret32(cpu, UINT32_MAX);
            return true;
        }
        uint32_t buf = memory.read<uint32_t>(linep);
        uint32_t cap = memory.read<uint32_t>(capp);
        const uint32_t want = static_cast<uint32_t>(line.size()) + 1;
        if (!buf || cap < want) {
            uint32_t grown = heap_.realloc(buf, want);
            // Nowhere to put it. -1 with the guest's own pointer left as it
            // was, rather than a length for a buffer that was never obtained.
            if (!grown) {
                NSLog(@"ios32: getline: no guest heap for %u bytes", want);
                ret32(cpu, UINT32_MAX);
                return true;
            }
            buf = grown;
            cap = want;
            memory.write<uint32_t>(linep, buf);
            memory.write<uint32_t>(capp, cap);
        }
        if (!range(buf, want)) return bail(sym.c_str());
        memory.writeBytes(buf, line.data(), line.size());
        memory.write<uint8_t>(buf + static_cast<uint32_t>(line.size()), 0);
        ret32(cpu, static_cast<uint32_t>(line.size()));
        return true;
    }
    }  // and on into case 193

    // ---- what device this is, and what it can reach
    //
    // An SDK of this era opens by asking the system in C what hardware it is
    // running on and whether the network is there, and both answers steer the
    // rest of its launch. Where the host has a real answer it is passed
    // through. Where it has none, the guest is told what a device with no
    // route out would say, because being offline is a state every app of this
    // era knows how to be in, and a function that is not there is not.

    // What the guest is told it is running on. One identifier, answered the
    // same through every route it can ask -- uname, sysctl by name and sysctl
    // by number -- because an app that reads one model from one query and a
    // different one from the next takes the branch meant for neither. A
    // simulator's own answer is "arm64", which no 2013 device table contains.
    case 193: {


    if (sym == "___error") {
        ret32(cpu, errnoCell());
        return true;
    }

    // An interface's number, which is an iPhone 5's on every host
    // (ios32/guest_network.h): en0 is 7 whether the host calls its own 11 or
    // has none, as x86Sim's Linux has not -- where this used to ask the
    // host, and answered 0 to the components that make an identifier of the
    // Wi-Fi address. A name the device has not, the empty one among them, is
    // 0 and ENXIO, as it answered.
    if (sym == "_if_nametoindex") {
        const std::string name = gstr(a.next());
        if (const net::Interface* i = net::named(name.c_str())) {
            ret32(cpu, i->index);
            return true;
        }
        return failWith(ENXIO, 0);
    }
    // The machine's name, which is not the host's to answer.
    //
    // This used to pass ::gethostname through, and on the Mac that is the
    // person's computer -- "<their name>-no-MacBook-Pro.local" -- handed to
    // five of the staged apps. It is the same question uname's nodename and
    // sysctl's kern.hostname ask, and all three answer this now, for the same
    // reason hw.machine answers iPhone6,1 rather than arm64: an app is
    // entitled to a consistent device and entitled to nothing about this one.
    //
    // kGuestHostname is what a phone really says. iOS 16 stopped telling an
    // unentitled app the name its owner chose and started answering the model
    // word for every device, so this is both era-safe and current.
    //
    // Into a buffer too small for it, cut and terminated, and success: Libc's
    // gethostname asks the kernel into a buffer of its own when the caller's is
    // under MAXHOSTNAMELEN + 1 and strncpy's the name across, as an iPhone 5
    // answered four bytes with "iPh". Under that size the whole buffer is
    // written, the name and then zeros, as strncpy writes it.
    if (sym == "_gethostname") {
        uint32_t buf = a.next(), len = a.next();
        const size_t have = strlen(kGuestHostname);
        constexpr size_t kMaxHostName = 256;  // MAXHOSTNAMELEN
        const size_t writes = len < kMaxHostName + 1 ? len : have + 1;
        if (!len || room(buf) < writes) return fail(EFAULT);
        char* out = cstr(buf);
        for (size_t i = 0; i < writes; ++i) out[i] = i < have ? kGuestHostname[i] : 0;
        out[writes - 1] = 0;
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_inet_addr") {
        ret32(cpu, ::inet_addr(gstr(a.next()).c_str()));
        return true;
    }
    if (sym == "_inet_aton") {
        std::string text = gstr(a.next());
        uint32_t out = a.next();
        struct in_addr addr {};
        int ok = ::inet_aton(text.c_str(), &addr);
        if (ok && out) {
            uint8_t* dst = range(out, 4);
            if (overflow) return bail("inet_aton");
            memcpy(dst, &addr.s_addr, 4);
        }
        ret32(cpu, static_cast<uint32_t>(ok));
        return true;
    }
    if (sym == "_inet_ntoa") {
        // Four bytes wide, so the address arrives in a register rather than
        // through a pointer, and the answer goes in the one buffer this hands
        // back every time -- which is what the real one does too.
        struct in_addr addr {};
        addr.s_addr = a.next();
        if (!inet_ntoa_cell_) inet_ntoa_cell_ = heap_.alloc(INET_ADDRSTRLEN);
        if (inet_ntoa_cell_) {
            const char* text = ::inet_ntoa(addr);
            size_t n = strnlen(text, INET_ADDRSTRLEN - 1);
            memory.writeBytes(inet_ntoa_cell_, text, n);
            memory.write<uint8_t>(inet_ntoa_cell_ + static_cast<uint32_t>(n), 0);
        }
        ret32(cpu, inet_ntoa_cell_);
        return true;
    }
    if (sym == "_inet_ntop") {
        int family = static_cast<int32_t>(a.next());
        uint32_t src = a.next(), dst = a.next(), size = a.next();
        const uint8_t* addr = range(src, family == AF_INET6 ? 16u : 4u);
        if (overflow) return bail("inet_ntop");
        char text[INET6_ADDRSTRLEN] = {};
        if (!::inet_ntop(family, addr, text, sizeof text)) return failWith(errno, 0);
        size_t n = strlen(text);
        if (size <= n) return failWith(ENOSPC, 0);
        uint8_t* out = range(dst, n + 1);
        if (overflow) return bail("inet_ntop");
        memcpy(out, text, n + 1);
        ret32(cpu, dst);
        return true;
    }
    if (sym == "_inet_pton") {
        int family = static_cast<int32_t>(a.next());
        std::string text = gstr(a.next());
        uint32_t dst = a.next();
        uint8_t addr[16] = {};
        int got = ::inet_pton(family, text.c_str(), addr);
        if (got < 0) return fail(errno);
        if (got == 1) {
            uint32_t width = family == AF_INET6 ? 16u : 4u;
            uint8_t* out = range(dst, width);
            if (overflow) return bail("inet_pton");
            memcpy(out, addr, width);
        }
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    if (sym == "_uname") {
        // Five fixed-width fields, 256 bytes each on both sides, which is what
        // makes this a copy rather than a translation -- the guest reads
        // `machine` as a C string out of the middle of the struct, at an offset
        // the compiler baked in, so a field written short is still a field the
        // next one starts after.
        constexpr uint32_t kFieldLen = 256;  // _SYS_NAMELEN
        uint32_t buf = a.next();
        uint8_t* dst = range(buf, 5 * kFieldLen);
        if (overflow) return bail("uname");
        struct utsname kernel {};
        ::uname(&kernel);
        // The machine is not the host's, and it is the field an app reads this
        // struct for at all. Nor is the node name: that is what this computer
        // is called, which on a Mac is usually what its owner is called. And
        // the kernel is the one of the system the guest is told it is on --
        // 15.6.0 under iOS 9.3.5, where the host's is a Darwin no iOS 9 had --
        // as kern.osrelease and kern.version say; see guestReleaseFor. A
        // version with no row keeps the host's.
        const GuestRelease* told = guestRelease();
        const char* fields[5] = {"Darwin", kGuestHostname,
                                 told ? told->darwin : kernel.release,
                                 told ? told->kernel : kernel.version, guestMachine()};
        memset(dst, 0, 5 * kFieldLen);
        for (int i = 0; i < 5; ++i)
            strncpy(reinterpret_cast<char*>(dst) + i * kFieldLen, fields[i], kFieldLen - 1);
        ret32(cpu, 0);
        return true;
    }
