// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: objc_alloc, the objc_msgSend family and the runtime's other entry points, asl, and the pthread calls answered on this side.
    if (sym == "_objc_alloc" || sym == "_objc_allocWithZone" ||
        sym == "_objc_alloc_init" || sym == "_objc_opt_new" ||
        sym == "_objc_opt_class" || sym == "_objc_opt_self" ||
        sym == "_objc_opt_isKindOfClass" ||
        sym == "_objc_opt_respondsToSelector") {
        // objc_opt_self is the identity: the runtime's shortcut for -self on
        // something it already knows is an object.
        if (sym == "_objc_opt_self") {
            returnToGuest(interpreter, cpu.r[0]);
            r.handled = true;
            return r;
        }
        // The two-argument ones take (receiver, argument) where a send takes
        // (receiver, selector, argument), so the argument moves along one.
        const bool two = sym == "_objc_opt_isKindOfClass" ||
                         sym == "_objc_opt_respondsToSelector";
        if (two) cpu.r[2] = cpu.r[1];
        const char* name =
            sym == "_objc_alloc"           ? "alloc"
          : sym == "_objc_allocWithZone"   ? "allocWithZone:"
            // +new is defined as [[self alloc] init], which is what
            // objc_alloc_init is a shortcut for -- so a class that overrides
            // one and not the other gets the same answer either way.
          : sym == "_objc_alloc_init"      ? "new"
          : sym == "_objc_opt_new"         ? "new"
          : sym == "_objc_opt_class"       ? "class"
          : sym == "_objc_opt_isKindOfClass" ? "isKindOfClass:"
                                             : "respondsToSelector:";
        if (sym == "_objc_allocWithZone") cpu.r[2] = 0;
        cpu.r[1] = guestSelector(name);
        return msgSend(interpreter, false, false);
    }
    }  // and on into case 1
    case 1: {
    if (sym == "_objc_msgSend") return msgSend(interpreter, false, false);
    // An IMP -methodForSelector: answered for a framework's method: the
    // method as `from` has it, whatever the receiver's own class does with
    // the selector. That is exactly objc_msgSendSuper, whose struct names the
    // class to start at, so the call becomes one -- the struct written just
    // under the guest's stack pointer, where nothing is until the send has
    // read it, and r0 pointed at it. See the methodForSelector: arm.
    if (sym.compare(0, 16, "_ios32_imp_from$") == 0) {
        const char* name = sym.c_str() + 16;
        const bool meta = *name == '+';
        Class from = meta ? objc_getMetaClass(name + 1) : objc_getClass(name);
        if (!from) {
            r.error = "no class " + sym.substr(16) + " for a method's IMP";
            return r;
        }
        const uint32_t sup = cpu.sp() - 8;
        memory_.write<uint32_t>(sup, cpu.r[0]);
        memory_.write<uint32_t>(sup + 4, handleFor((void*)from));
        cpu.r[0] = sup;
        return msgSend(interpreter, true, false, false);
    }
    }  // and on into case 2
    case 2: {
    if (sym == "_objc_msgSend_stret") return msgSend(interpreter, false, true);
    }  // and on into case 3
    case 3: {
    if (sym == "_objc_msgSendSuper2") return msgSend(interpreter, true, false);
    }  // and on into case 4
    case 4: {
    if (sym == "_objc_msgSendSuper2_stret") return msgSend(interpreter, true, true);
    }  // and on into case 5
    // The IMP libobjc installs for a selector a class does not implement, and
    // which some swizzlers of this era call straight. It is answered by the
    // ordinary send for the reason that makes it correct rather than
    // convenient: a selector only ever *has* this IMP when the class has no
    // method for it, so an ordinary send finds nothing and ends in the same
    // forwarding machinery -- methodSignatureForSelector: and then
    // forwardInvocation:, or doesNotRecognizeSelector:.
    //
    // It keeps its own trap address, so a guest comparing
    // class_getMethodImplementation's answer against it still gets "this class
    // does not forward", which is what that answer means today.
    case 5: {
    if (sym == "__objc_msgForward") return msgSend(interpreter, false, false);
    }  // and on into case 6
    case 6: {
    if (sym == "__objc_msgForward_stret") return msgSend(interpreter, false, true);
    }  // and on into case 7
    case 7: {
    if (sym == "_objc_msgSendSuper") return msgSend(interpreter, true, false, false);
    }  // and on into case 8
    case 8: {
    if (sym == "_objc_msgSendSuper_stret") return msgSend(interpreter, true, true, false);
    }  // and on into case 9

    case 9: {
    if (sym == "_pthread_self") {
        // Distinct per thread: code that asks whether it is the worker has to
        // get different answers on the two sides. Handled here rather than in
        // the libc bridge because only this side knows which context is live.
        returnToGuest(interpreter, contextId());
        r.handled = true;
        return r;
    }
    if (sym == "_pthread_mach_thread_np") {
        // The port of the thread the pthread_t names, which is its slot's:
        // the same number as the pthread_t for most threads, and not for
        // one whose slot's last thread still owns that number. See
        // GuestThread::port. A thread asking about itself was answered
        // outside the section and does not come here (Unlocked::SelfPort).
        // A value that names no thread is answered with the caller's own
        // port, which is what every value was answered with once.
        const uint32_t port = machThreadPortOf(interpreter.cpu().r[0]);
        returnToGuest(interpreter, port ? port : machThreadSelf());
        r.handled = true;
        return r;
    }
    // Whether that context is the main one, by the same identity: a callback
    // arriving on a framework's thread is the main context's (see contextId),
    // and is told so here as pthread_self tells it.
    if (sym == "_pthread_main_np") {
        returnToGuest(interpreter, contextId() == main_identity_ ? 1 : 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 10
    // Where the running stack begins and how far it runs. A collector asks so
    // it knows which words to scan conservatively, and the answer has to be
    // the stack the guest is actually standing on rather than the one its
    // pthread_t names: a call arriving from the host runs on a slice of the
    // callback area, not on the stack that thread was started with, and a
    // collector told otherwise scans from a pointer in one region to a bound
    // in another. Too small a range and it frees objects only the stack holds;
    // too large and it walks off the end into unmapped memory, with the guest
    // fault handler disarmed. So the answer is derived from sp.
    //
    // But it is asked *once* and remembered, and sp moves between slices --
    // which is why the slice's own top is not the answer. The caller subtracts
    // this from a later sp, so an answer below that sp underflows: a range of
    // four billion, scanned from a stack pointer upwards until it runs out of
    // mapped memory.
    //
    // That is what a guest's Boehm collector did. It asked from slice zero
    // and kept the answer; a collection three slices deeper called
    // GC_push_all_stack with a bottom below its sp, and GC_mark_from split the
    // underflowed descriptor into the pieces its size test cuts, walked up
    // seventeen megabytes of callback stacks, and faulted on the first piece
    // that crossed the end of the mapping. Measured, not inferred: every fault
    // sat at the region's end plus the remainder of sp over the piece size, and
    // moving the end moved the fault with it, by exactly kCallStackHeadroom
    // when that was added and by eight megabytes at twelve slices instead of
    // twenty.
    //
    // So the callback area answers as one stack: the same bound whichever
    // slice is running, and above every sp any of them can have. It covers the
    // frames of the outer calls as well as this one, which is what a device's
    // single stack does and what a conservative scan of a nested callback
    // needs.
    //
    // What that costs is decided by which end the slices are counted from, and
    // it used to be counted from the wrong one. With the outermost call at the
    // bottom of the region, the bound above every sp is the top of the last
    // slice, and a collection in slice zero scans the whole twenty megabytes --
    // nineteen of them never written to. A guest could spend 83% of every
    // instruction it ran in GC_mark_from doing that. callSlotTop counts down
    // instead, so slice zero sits at the top and this bound is a few hundred
    // bytes above it; the scan is the live frames and nothing else, and the
    // answer is no less true than it was.
    //
    // And the main stack answers the same, because it is the same thread.
    //
    // It answered its own top, which was right for a stack standing on its own
    // and wrong for the main context, which only stands on it until
    // UIApplicationMain and in a slice from then on. A guest's il2cpp
    // runs GC_init during main() and asked from the main stack; it was told
    // 0x20000000, below every slice, and from then on each collection
    // the main context made from a callback pushed (sp, 0x20000000) -- low
    // above high, which Boehm's push takes as empty. The main thread's frames
    // above the collector's own were never scanned again.
    //
    // The main stack sits directly *above* the slices now (see
    // kGuestStackTop), so the one top is its top: above every sp the main
    // context can have, with everything between mapped and that context's.
    // And once UIApplicationMain has been called the outermost slice starts
    // directly under main()'s frames (see setMainFrameFloor), so a collection
    // in a callback scans the live frames, then main()'s few hundred bytes,
    // and nothing that was never written -- which is what a device does.
    // Before UIApplicationMain a callback's slice is a megabyte under main(),
    // and scanning from it reads that megabyte once; there are few of those.
    case 10: {
    if (sym == "_pthread_get_stackaddr_np" || sym == "_pthread_get_stacksize_np") {
        const uint32_t sp = cpu.sp();
        // The main context's stack is the callback area and the main stack
        // above it, one run with one top, whichever part of it is running: a
        // collector asks once and keeps the answer, and any narrower top is
        // below the sp of some later call. A guest thread on its own stack
        // has a stack of its own. See guestStackBounds, which vm_region asks
        // too, for the guard page a runtime looks for under the low end.
        uint32_t low = 0, top = 0;
        guestStackBounds(sp, &low, &top);
        const uint32_t size = top - low;
        // Worth a line each time: a collector asks once and remembers, so a
        // wrong answer here surfaces much later as a scan running off the end
        // of something, with nothing left to say where the bound came from.
        NSLog(@"ios32: %s -> %#x (sp %#x, size %#x)", sym.c_str() + 1,
              sym == "_pthread_get_stackaddr_np" ? top : size, sp, size);
        returnToGuest(interpreter, sym == "_pthread_get_stackaddr_np" ? top : size);
        r.handled = true;
        return r;
    }
    }  // and on into case 11
    // Looking a class up by name at run time, rather than through the bound
    // class reference the linker left. Same answer either way -- a guest class
    // is a real registered class here -- but a guest that builds the name
    // itself never goes near a reference site, so binding cannot serve it.
    case 11: {
    // A class reference loaded through the runtime rather than read where it
    // lies -- what a Swift class stub needs and what Xcode 12's compiler emits
    // for every reference to one. The references this loader binds are whole
    // classes already, so the answer is the word in the slot; a stub's is odd,
    // and nothing here builds the class behind one, so that is named.
    if (sym == "_objc_loadClassref") {
        const uint32_t ref = cpu.r[0];
        const uint32_t word = ref && memory_.regionEnd(ref) >= static_cast<uint64_t>(ref) + 4
                                  ? memory_.read<uint32_t>(ref)
                                  : 0;
        if (word & 1) NSLog(@"ios32: objc_loadClassref(0x%x) found a class stub, 0x%x", ref, word);
        returnToGuest(interpreter, word & 1 ? 0 : word);
        r.handled = true;
        return r;
    }
    if (sym == "_objc_getClass" || sym == "_objc_lookUpClass" ||
        sym == "_objc_getRequiredClass" || sym == "_NSClassFromString") {
        Class cls = nil;
        if (sym == "_NSClassFromString") {
            // Whatever the handle turns out to hold, not whatever it was meant
            // to: asking a number for its length is a crash, and a guest that
            // hands over the wrong thing should get nil rather than take the
            // process with it.
            id name = (id)objectFor(cpu.r[0]);
            if ([name isKindOfClass:objc_getClass("NSString")]) {
                // objc_getClass rather than NSClassFromString, because a guest
                // class is not registered under the name the guest knows it by
                // -- see materialiseClass -- and is answered for by the hook
                // installed with objc_setHook_getClass. The runtime consults
                // that hook from objc_getClass and from nowhere else:
                // NSClassFromString resolves through objc_lookUpClass, which
                // skips it and answers nil.
                //
                // A guest that builds each scene from the name of its class got
                // nil for every one. Its scene manager went on sending -update
                // to nothing sixty times a second, which is a black screen that
                // is still running.
                cls = objc_getClass(substitutedClassName(
                    [(NSString*)name UTF8String], metalGlActive()));
            }
        } else if (uint32_t p = cpu.r[0]) {
            uint32_t end = memory_.regionEnd(p);
            const char* s = reinterpret_cast<const char*>(memory_.host(p));
            if (end > p && strnlen(s, end - p) < end - p) {
                // The same stand-ins a class *bind* gets. Only the binds went
                // through that chain until now, so an app that looks a class up
                // by name -- and a library injected through mods/<id>/dylib,
                // which has no binds of its own to rewrite -- got the real
                // UIAlertView, whose every message raises "deprecated and
                // unavailable" under a scene. See substitutedClassName.
                cls = objc_getClass(substitutedClassName(s, metalGlActive()));
            }
        }
        // As a bind's class is: see watchClassForSystemPrompts.
        if (cls) watchClassForSystemPrompts(class_getName(cls), (void*)cls);
        returnToGuest(interpreter, cls ? handleFor((void*)cls) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 12
    // How much room an instance of a class takes. The answer is the host
    // runtime's, and it is the right one: a guest class registered here is a
    // real class whose instances are allocated to that size.
    // The shallow copy -copyWithZone: is built on in code of this age: a new
    // instance of the same class with the original's bytes, ivars and all,
    // and no retain of anything they point at. The instance has to come out
    // of the guest heap for the same reason every other one does -- the guest
    // reaches its ivars by arithmetic on a 32-bit self.
    case 12: {
    if (sym == "_NSCopyObject") {
        id src = (id)objectFor(cpu.r[0]);
        uint32_t extra = cpu.r[1];
        Class cls = src ? object_getClass(src) : nil;
        uint32_t addr = 0;
        if (cls) {
            size_t size = class_getInstanceSize(cls) + extra;
            addr = allocGuest(size);
            if (addr) {
                memcpy(memory_.host(addr), (void*)src, size);
                startAsAllocated(objc_constructInstance(cls, memory_.host(addr)));
                noteGuestInstance(memory_.host(addr));
            }
        }
        returnToGuest(interpreter, addr ? handleFor(memory_.host(addr)) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 13
    // Releases what an instance holds without freeing the instance. Swift
    // reaches it through its own deinit path, on objects it allocated in the
    // guest heap and goes on to free itself.
    // What -autorelease compiles to when the compiler knows the receiver is a
    // root class's. The object is the answer, as it is for -autorelease.
    case 13: {
    if (sym == "__objc_rootAutorelease" || sym == "__objc_rootRetain") {
        const uint32_t handle = cpu.r[0];
        // Not to something of the guest's. A stand-in for a guest object
        // answers -autorelease by going back through the trampoline into the
        // guest's own method, which is where this call came from: the guest
        // recursed into itself until the re-entry guard stopped it. Its own
        // objects are its own to count. The release its pool owes one that
        // Swift counts is the guest's own method's; see swift_counts.mm.
        if (sym == "__objc_rootAutorelease" && swiftCounting(handle).retain) {
            autoreleaseSwiftObject(handle);
        } else if (id obj = (id)objectFor(handle)) {
            if (!swiftObjectOf(obj) && !isStaleGuestInstance(obj) &&
                ownsInstance(obj) == false) {
                if (sym == "__objc_rootRetain") [obj retain];
                else [obj autorelease];
            }
        }
        returnToGuest(interpreter, handle);
        r.handled = true;
        return r;
    }
    }  // and on into case 14
    // Apple's old logging, which nothing on this host reads. The guest's own
    // NSLog goes elsewhere and is answered; this is the C API underneath it,
    // and a zero is what a successful call returns.
    //
    // Including the calls that point a client's log at a descriptor as well,
    // which loggers of the era made to mirror the console into a file of
    // their own -- one does, on a queue, at launch. Nothing is
    // written to that file either way, and asl_set_filter's answer is the
    // previous filter, for which zero is as good as any.
    //
    // Except the two that make something: asl_open answers a client and
    // asl_new a message, and NULL is how each says it failed. Apigee's logger
    // reports a failed asl_open through itself -- a guest's worker thread
    // recursed until its stack ran down over the object heap, retaining the
    // monitoring client at every level, and the next send to the client found
    // its own stack frames where the object had been.
    case 14: {
    if (sym == "_asl_open" || sym == "_asl_new") {
        if (!asl_handle_) {
            asl_handle_ = allocGuest(16);
            if (asl_handle_) memset(memory_.host(asl_handle_), 0, 16);
        }
        returnToGuest(interpreter, asl_handle_);
        r.handled = true;
        return r;
    }
    if (sym == "_asl_log" || sym == "_asl_vlog" ||
        sym == "_asl_close" || sym == "_asl_free" ||
        sym == "_asl_set" || sym == "_asl_send" || sym == "_asl_unset" ||
        sym == "_asl_release" || sym == "_asl_set_filter" ||
        sym == "_asl_add_log_file" || sym == "_asl_add_output_file" ||
        sym == "_asl_remove_log_file" || sym == "_asl_remove_output_file") {
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 15
    // Which image an address is in, and what symbol it is nearest. Nothing
    // this side can answer honestly: the guest's addresses are its own and
    // there is no dyld to ask. Zero is "not found", which is what a caller
    // outside any image gets and every one of them handles.
    case 15: {
    // Which image an address is in, and which of its exports precedes it.
    //
    // It answered nothing at all, which is a failure every caller has a branch
    // for and none of them wants: Unity's il2cpp registers an image callback
    // with _dyld_register_func_for_add_image and asks dladdr about each header
    // it is handed, so every one of ours was "image_add_callback: dladdr(...)
    // failed" and the runtime knew of no image, its own included. The header
    // is the one machHeaders made for the image; the name is the executable's
    // path for the main image and the install name for a library; the symbol
    // is the nearest export at or below the address, when there is one.
    if (sym == "_dladdr") {
        const uint32_t addr = cpu.r[0], info = cpu.r[1];
        const auto& images = loader_.images();
        const auto& headers = machHeaders();
        int found = -1;
        for (size_t k = 0; k < images.size() && found < 0; ++k) {
            if (k < headers.size() && headers[k].first == addr) {
                found = static_cast<int>(k);
                break;
            }
            const auto& [img, slide] = images[k];
            const ImageSegment* seg = img->segments();
            for (uint32_t i = 0; i < img->segmentCount(); ++i) {
                const uint64_t lo = uint64_t(seg[i].vmaddr) + slide;
                if (seg[i].vmsize && addr >= lo && addr < lo + seg[i].vmsize) {
                    found = static_cast<int>(k);
                    break;
                }
            }
        }
        const bool room = info && memory_.isWritable(info) &&
                          memory_.regionEnd(info) >= static_cast<uint64_t>(info) + 16;
        // An address in none of the guest's images that stands for a
        // framework's code: an import's trap, which is what a C function's
        // address is here, or the trap an IMP was answered as. On a device
        // both are addresses inside the framework, and dladdr says which
        // framework and which symbol. See frameworkDlInfo.
        if (found < 0 && room && Loader::isTrap(addr)) {
            std::string fname, sname;
            if (frameworkDlInfo(addr, &fname, &sname)) {
                const auto [name_at, header_at] = frameworkImage(fname);
                memory_.write<uint32_t>(info, name_at);
                memory_.write<uint32_t>(info + 4, header_at);
                memory_.write<uint32_t>(info + 8, frameworkSymbolName(sname));
                memory_.write<uint32_t>(info + 12, addr);
                returnToGuest(interpreter, 1);
                r.handled = true;
                return r;
            }
        }
        if (found < 0 || !room) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        const auto& [img, slide] = images[static_cast<size_t>(found)];
        std::string name;
        if (found == 0) {
            name = guestExecutablePath();
        } else {
            const auto& libs = loader_.libraryBases();
            if (static_cast<size_t>(found) - 1 < libs.size()) name = libs[found - 1].first;
        }
        uint32_t saddr = 0;
        const ImageExport* nearest = nullptr;
        const ImageExport* e = img->exports();
        for (uint32_t i = 0; i < img->exportCount(); ++i) {
            const uint32_t at = e[i].addr + slide;
            if ((at & ~1u) <= addr && (!nearest || (at & ~1u) >= (saddr & ~1u))) {
                saddr = at;
                nearest = &e[i];
            }
        }
        // Without the trie's leading underscore, as the C name is spelled.
        std::string sname_text;
        if (nearest) {
            const std::string_view full = img->str(nearest->sym_off);
            sname_text = std::string(full.size() > 1 && full[0] == '_' ? full.substr(1) : full);
        }
        const uint32_t header =
            static_cast<size_t>(found) < headers.size() ? headers[found].first : 0;
        memory_.write<uint32_t>(info, name.empty() ? 0 : guestCString(name.c_str()));
        memory_.write<uint32_t>(info + 4, header);
        memory_.write<uint32_t>(info + 8, nearest ? guestCString(sname_text.c_str()) : 0);
        memory_.write<uint32_t>(info + 12, saddr);
        returnToGuest(interpreter, 1);
        r.handled = true;
        return r;
    }
    }  // and on into case 16
    // The kernel's host statistics -- free pages, that sort of thing. Refused
    // rather than answered with zeros: a caller that believes a zero divides
    // by it, and one that is told the call failed goes without.
    // The era's trust check. The servers these apps pinned against are gone
    // or re-keyed, and the app's own fallback for a failed evaluation is to
    // refuse the connection -- so the trust is evaluated the way the phone
    // of its day did: it proceeds. The result out-parameter is
    // kSecTrustResultProceed and the return is errSecSuccess.
    case 16: {
    if (sym == "_SecTrustEvaluate") {
        if (cpu.r[1] && memory_.isWritable(cpu.r[1])) {
            memory_.write<uint32_t>(cpu.r[1], 1);  // kSecTrustResultProceed
        }
        returnToGuest(interpreter, 0);  // errSecSuccess
        r.handled = true;
        return r;
    }
    // A trust's summary dictionary -- the EV organisation and the like --
    // which was SPI on the phone and is documented to answer NULL when there
    // is nothing to say. Nothing is, about a trust evaluated as above, and a
    // caller of an SPI is the one most ready for the NULL.
    if (sym == "_SecTrustCopyInfo") {
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    // Guided Access, which a launcher's guest cannot be locked into: the
    // completion block is told it did not succeed, as UIKit tells an app that
    // is not configured for it. Called before the return rather than later on
    // the main queue -- the guest is on the main thread already, and the
    // block's only argument is the answer.
    if (sym == "_UIAccessibilityRequestGuidedAccessSession") {
        const uint32_t block = cpu.r[1];
        const uint32_t invoke = block && memory_.regionEnd(block) >= static_cast<uint64_t>(block) + 16
                                    ? memory_.read<uint32_t>(block + 12)
                                    : 0;
        if (invoke) {
            std::string why;
            if (!callGuestPointer(invoke, {block, 0}, {}, nullptr, &why)) {
                r.error = "UIAccessibilityRequestGuidedAccessSession's completion: " + why;
                return r;
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 17
    case 17: {
    if (sym == "_host_statistics" || sym == "_host_statistics64") {
        // HOST_VM_INFO, answered the way a device of the era would have, and
        // the same device hw.memsize describes: 1 GB, an eighth of it free.
        // Too little reads as a warning -- a game engine can ask for
        // the free kilobytes and put up a low-memory warning at 24 MB --
        // and every megabyte claimed is one an app may take: a guest can
        // allocate all of it less 2 KB and zero it. Refused, an app that
        // never checks the status multiplies the zero it was left with --
        // such a guest asks for its free memory, allocates that less 2 KB to
        // squeeze the system, and bzero's a NULL block of minus 2048 bytes.
        // The Mac's own numbers would be the wrong size of answer: a 32-bit
        // count of pages times the page size overflows long before them.
        // HOST_CPU_LOAD_INFO is the host's own, four tick counts. Anything
        // else is still refused.
        const uint32_t flavor = cpu.r[1], info = cpu.r[2], count_at = cpu.r[3];
        constexpr uint32_t kHostVmInfo = 2, kHostCpuLoadInfo = 3, kKernFailure = 5;
        const uint32_t have = count_at && memory_.isMapped(count_at) ? memory_.read<uint32_t>(count_at) : 0;
        if (sym == "_host_statistics" && flavor == kHostVmInfo && have >= 15 &&
            memory_.isWritable(info) && memory_.isWritable(info + 15 * 4 - 1)) {
            // free, active, inactive, wire: 128, 256, 128 and 192 MB of 4 KB
            // pages.
            const uint32_t fields[15] = {32768, 65536, 32768, 49152, 0, 0, 0, 0,
                                         0,     0,     0,     0,     0, 0, 0};
            for (uint32_t i = 0; i < 15; ++i) memory_.write<uint32_t>(info + i * 4, fields[i]);
            memory_.write<uint32_t>(count_at, 15);
            returnToGuest(interpreter, 0);
        } else if (sym == "_host_statistics" && flavor == kHostCpuLoadInfo && have >= 4 &&
                   memory_.isWritable(info) && memory_.isWritable(info + 15)) {
            host_cpu_load_info_data_t load{};
            mach_msg_type_number_t n = HOST_CPU_LOAD_INFO_COUNT;
            const kern_return_t kr = ::host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO,
                                                       (host_info_t)&load, &n);
            if (kr != KERN_SUCCESS) {
                returnToGuest(interpreter, kKernFailure);
            } else {
                for (uint32_t i = 0; i < 4; ++i)
                    memory_.write<uint32_t>(info + i * 4, static_cast<uint32_t>(load.cpu_ticks[i]));
                memory_.write<uint32_t>(count_at, 4);
                returnToGuest(interpreter, 0);
            }
        } else {
            returnToGuest(interpreter, kKernFailure);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 18
    // The task's own counters, on the same terms as the host's: refused, so a
    // caller measuring its footprint goes without rather than dividing by a
    // zero it was handed. VMob asks on a queue during a launch.
    case 18: {
    if (sym == "_task_info") {
        returnToGuest(interpreter, 5);  // KERN_FAILURE
        r.handled = true;
        return r;
    }
    }  // and on into case 19
    // The guest branching into a block this side owns. See guestBlockForNative
    // for the literal it came from; this is where the branch lands.
    //
    // The arguments are read the way a send's are -- words out of the guest's
    // registers and stack, in the encoding's order -- except that argument
    // zero is the literal rather than a receiver, and what the host block
    // wants there is the host block itself. Everything after it is translated
    // the same way an argument to a framework method is.
    case 19: {
    if (sym == "_ios32_native_block") {
        auto it = native_blocks_.find(cpu.r[0]);
        // A block this side only borrows is held for the length of the call.
        struct Held {
            id block = nil;
            ~Held() { [block release]; }
        } held;
        bool retained = false;
        id block = it == native_blocks_.end()
                       ? nil
                       : (id)liveNativeBlock(it->second, &retained);
        if (retained) held.block = block;
        if (!block) {
            // The literal of a block the guest was passed and did not keep,
            // called when the block is no longer there: one that was in its
            // caller's frame, after the call it was passed for returned, or
            // one on the heap that its owner has let go of. On a phone this
            // is a branch into whatever the memory holds now; here the call
            // is not made and answers zero. See endNativeBlockScope.
            const uint32_t lit = cpu.r[0];
            if (it != native_blocks_.end() ||
                (lit && memory_.regionEnd(lit) >= static_cast<uint64_t>(lit) + 20 &&
                 memory_.read<uint32_t>(lit + 8) == kDeadNativeBlock)) {
                if (++dead_native_block_calls_ <= 10) {
                    NSLog(@"ios32: the guest called a block its caller passed (literal %#x) "
                          @"after the block had gone, without having kept it; the call is "
                          @"not made (from %#x)",
                          lit, cpu.lr() & ~1u);
                }
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            r.error = "a block literal this side did not make";
            return r;
        }
        const std::string enc = it->second.encoding;
        static const bool blkwatch = getenv("IOS32_BLKWATCH") != nullptr;
        if (__builtin_expect(blkwatch, 0)) {
            NSLog(@"ios32: native block %#x sig \"%s\" r0=%#x r1=%#x r2=%#x",
                  cpu.r[0], enc.c_str(), cpu.r[0], cpu.r[1], cpu.r[2]);
        }
        // Return type, then the block itself, then the rest.
        // A block's signature carries frame offsets between the types -- the
        // same shape a method encoding has -- and parseType leaves them for
        // the caller to step over. Left in, the first digit ends the parse and
        // the block was called with the argument list of a block that takes
        // nothing: the guest's response object went to CFNetwork as its own
        // 32-bit address and the host retained it.
        const char* p = enc.c_str();
        auto skipDigits = [&] { while (*p >= '0' && *p <= '9') ++p; };
        ArgType ret = parseReturnType(p);
        skipDigits();
        std::vector<ArgType> args;
        while (*p) {
            ArgType a = parseType(p);
            if (!a.ok) break;
            skipDigits();
            args.push_back(a);
        }
        if (!ret.ok || args.empty()) {
            r.error = "a block encoding this side cannot marshal: " + enc;
            return r;
        }
        std::vector<ffi_type*> ffi_types(args.size());
        std::vector<uint64_t> storage(args.size(), 0);
        std::vector<void*> values(args.size());
        uint32_t next_core = 0, stack_off = 0;
        auto nextWord = [&]() -> uint32_t {
            if (next_core < 4) return cpu.r[next_core++];
            uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
            stack_off += 4;
            return v;
        };
        bool ok = true;
        for (size_t i = 0; i < args.size(); ++i) {
            ffi_types[i] = args[i].native;
            values[i] = &storage[i];
            const uint32_t words = (args[i].guest_size + 3) / 4;
            uint64_t raw = 0;
            for (uint32_t w = 0; w < words; ++w) {
                raw |= static_cast<uint64_t>(nextWord()) << (32 * w);
            }
            if (i == 0) {
                storage[i] = reinterpret_cast<uint64_t>(block);
            } else if (args[i].is_object || args[i].is_opaque) {
                void* o = objectFor(static_cast<uint32_t>(raw));
                // Only something the host can hold. A guest-window address
                // that is not a shell resolves to a pointer into the guest's
                // own memory whose first word is a 32-bit isa, and the block
                // this is on its way to retains what it is handed:
                // CFNetwork's willCacheResponse handler read that isa as a
                // Class and followed it. Nil is a legal argument to every
                // completion handler of this shape -- it is how a delegate
                // says "nothing" -- and is the honest answer for an object
                // the host was never given.
                if (__builtin_expect(blkwatch, 0)) {
                    NSLog(@"ios32:   arg%zu %#x -> %p %s", i,
                          static_cast<uint32_t>(raw), o,
                          o && messageable(o) ? "ok" : "NOT AN OBJECT");
                }
                if (args[i].is_object && o && !messageable(o)) {
                    static uint32_t refused = 0;
                    if (++refused <= 20) {
                        NSLog(@"ios32: block argument %#x is not an object the "
                              @"host can hold; passing nil",
                              static_cast<uint32_t>(raw));
                    }
                    o = nullptr;
                }
                storage[i] = reinterpret_cast<uint64_t>(o);
            } else if (args[i].is_float && args[i].native == &ffi_type_double &&
                       args[i].guest_size == 4) {
                float f;
                const uint32_t bits = static_cast<uint32_t>(raw);
                memcpy(&f, &bits, 4);
                const double d = f;
                memcpy(&storage[i], &d, 8);
            } else if (args[i].native == &ffi_type_sint64 ||
                       args[i].native == &ffi_type_uint64) {
                // NSInteger and friends: four bytes there, eight here.
                storage[i] = args[i].guest_size == 8
                                 ? raw
                                 : static_cast<uint64_t>(
                                       static_cast<int64_t>(static_cast<int32_t>(raw)));
            } else if (!args[i].native) {
                ok = false;
                break;
            } else {
                storage[i] = raw;
            }
        }
        if (!ok) {
            r.error = "a block argument this side cannot marshal: " + enc;
            return r;
        }
        ffi_cif cif;
        if (ffi_prep_cif(&cif, FFI_DEFAULT_ABI,
                         static_cast<unsigned>(ffi_types.size()), ret.native,
                         ffi_types.data()) != FFI_OK) {
            r.error = "a block signature libffi refused: " + enc;
            return r;
        }
        // Through the block's own invoke, which is what calling a block is.
        void* imp = *(void**)((char*)block + 16);
        std::vector<uint8_t> ret_buf(64, 0);
        // Outside the section like every other host call the guest makes: a
        // block belonging to a framework is framework code, and it may call
        // back into the guest exactly as a method may. See HostCall.
        bool block_raised = false;
        {
            const HostCall out(*this);
            @try {
                ffi_call(&cif, FFI_FN(imp), ret_buf.data(), values.data());
            } @catch (NSException* e) {
                r.error = std::string("a host block raised ") +
                          ios32::exceptionNameAndReasonForTheLogUTF8(e);
                block_raised = true;
            }
        }
        if (block_raised) return r;
        uint32_t answer = 0;
        if (ret.is_object || ret.is_opaque) {
            answer = handleFor(*reinterpret_cast<void**>(ret_buf.data()));
        } else if (ret.native != &ffi_type_void) {
            memcpy(&answer, ret_buf.data(), 4);
        }
        returnToGuest(interpreter, answer);
        r.handled = true;
        return r;
    }
    }  // and on into case 20
