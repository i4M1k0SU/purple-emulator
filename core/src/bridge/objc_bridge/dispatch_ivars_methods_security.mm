// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: ivars and methods of the runtime, the Security calls, and the first of libdispatch.
    if (sym == "_ivar_getOffset" || sym == "_ivar_getName" ||
        sym == "_ivar_getTypeEncoding") {
        Ivar iv = (Ivar)opaqueFor(cpu.r[0]);
        uint32_t v = 0;
        if (iv) {
            if (sym == "_ivar_getOffset") {
                // The guest adds it to its own object, which for a class laid
                // out the guest's way is the guest's block.
                const uint32_t fixed = fixedIvarOffset((const void*)iv);
                v = fixed != UINT32_MAX ? fixed : static_cast<uint32_t>(ivar_getOffset(iv));
            } else {
                const char* s = sym == "_ivar_getName" ? ivar_getName(iv)
                                                       : ivar_getTypeEncoding(iv);
                // A guest class's ivar is registered under an opaque encoding;
                // the guest is told the one its own image declared.
                std::string type;
                if (sym == "_ivar_getTypeEncoding" && s) {
                    auto own = ivar_guest_types_.find((const void*)iv);
                    type = own != ivar_guest_types_.end() ? own->second : typeTheGuestReads(s);
                    s = type.c_str();
                }
                v = s ? guestCString(s) : 0u;
            }
        }
        returnToGuest(interpreter, v);
        r.handled = true;
        return r;
    }
    }  // and on into case 66
    // The ivar accessors that take an object. object_getInstanceVariable also
    // hands the Ivar back through a pointer the guest supplied, and that
    // pointer is one guest word wide, so the token goes there rather than the
    // host's own.
    case 66: {
    if (sym == "_object_getIvar" || sym == "_object_setIvar") {
        id target = (id)objectFor(cpu.r[0]);
        Ivar iv = (Ivar)opaqueFor(cpu.r[1]);
        uint32_t v = 0;
        if (target && iv) {
            if (uint32_t* word = guestIvarWord(target, iv)) {
                if (sym == "_object_getIvar") v = *word;
                else *word = cpu.r[2];
            } else if (!ivarHoldsAnObject(iv)) {
                uint32_t* at = reinterpret_cast<uint32_t*>(reinterpret_cast<uint8_t*>(target) +
                                                           ivar_getOffset(iv));
                if (sym == "_object_getIvar") v = *at;
                else *at = cpu.r[2];
            } else if (sym == "_object_getIvar") {
                v = handleFor((void*)object_getIvar(target, iv));
            } else {
                object_setIvar(target, iv, (id)objectFor(cpu.r[2]));
            }
        }
        returnToGuest(interpreter, v);
        r.handled = true;
        return r;
    }
    }  // and on into case 67
    case 67: {
    // The setter's half: an object ivar takes the object, anything else the
    // guest's word as it is -- the ivar's type says which, and its offset
    // where in the instance it lives.
    if (sym == "_object_setInstanceVariable") {
        id target = (id)objectFor(cpu.r[0]);
        std::string name = guestString(cpu.r[1]);
        Ivar iv = target && !name.empty()
                      ? class_getInstanceVariable(object_getClass(target), name.c_str())
                      : nullptr;
        if (iv) {
            if (uint32_t* word = guestIvarWord(target, iv))
                *word = cpu.r[2];
            else if (ivarHoldsAnObject(iv))
                object_setIvar(target, iv, (id)objectFor(cpu.r[2]));
            else
                *reinterpret_cast<uint32_t*>(reinterpret_cast<uint8_t*>(target) + ivar_getOffset(iv)) = cpu.r[2];
        }
        // IOS32_IVARWATCH: what the guest wrote by name, and whether there was
        // an ivar of that name to write. MonoTouch keeps its managed peer's GC
        // handle this way, in __monoObjectGCHandle.
        static const bool ivarwatch = getenv("IOS32_IVARWATCH") != nullptr;
        if (ivarwatch) {
            NSLog(@"ios32: object_setInstanceVariable(%s %#x, %s, %#x) %s (rc %lu)",
                  target ? object_getClassName(target) : "nil", cpu.r[0], name.c_str(),
                  cpu.r[2], iv ? ivar_getTypeEncoding(iv) : "no such ivar",
                  target ? (unsigned long)((NSUInteger (*)(id, SEL))class_getMethodImplementation(
                                 [NSObject class], @selector(retainCount)))(target, @selector(retainCount))
                         : 0ul);
        }
        returnToGuest(interpreter, metadataHandle(iv));
        r.handled = true;
        return r;
    }
    if (sym == "_object_getInstanceVariable") {
        id target = (id)objectFor(cpu.r[0]);
        std::string name = guestString(cpu.r[1]);
        uint32_t out = cpu.r[2];
        Ivar iv = target && !name.empty()
                      ? class_getInstanceVariable(object_getClass(target), name.c_str())
                      : nullptr;
        if (out) {
            const uint32_t* word = iv ? guestIvarWord(target, iv) : nullptr;
            if (!word && iv && !ivarHoldsAnObject(iv))
                word = reinterpret_cast<const uint32_t*>(reinterpret_cast<uint8_t*>(target) +
                                                         ivar_getOffset(iv));
            memory_.write<uint32_t>(out, word ? *word
                                      : iv ? handleFor((void*)object_getIvar(target, iv))
                                           : 0u);
        }
        static const bool ivarwatch = getenv("IOS32_IVARWATCH") != nullptr;
        if (ivarwatch) {
            NSLog(@"ios32: object_getInstanceVariable(%s %#x, %s) -> %#x %s (rc %lu)",
                  target ? object_getClassName(target) : "nil", cpu.r[0], name.c_str(),
                  out && memory_.isMapped(out) ? memory_.read<uint32_t>(out) : 0u,
                  iv ? ivar_getTypeEncoding(iv) : "no such ivar",
                  target ? (unsigned long)((NSUInteger (*)(id, SEL))class_getMethodImplementation(
                                 [NSObject class], @selector(retainCount)))(target, @selector(retainCount))
                         : 0ul);
        }
        returnToGuest(interpreter, metadataHandle(iv));
        r.handled = true;
        return r;
    }
    }  // and on into case 68
    // A method as a Method rather than as an IMP, which is what a guest that
    // means to swizzle asks for. The IMP behind it is never handed over: it is
    // a host address in the general case, and a guest that called it directly
    // would be jumping outside its own address space.
    case 68: {
    if (sym == "_class_getInstanceMethod" || sym == "_class_getClassMethod") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& cs = cachedSelector(cpu.r[1]);
        SEL sel = (SEL)cs.sel;
        Method m = cls && sel ? (sym == "_class_getInstanceMethod"
                                     ? class_getInstanceMethod(cls, sel)
                                     : class_getClassMethod(cls, sel))
                              : nullptr;
        returnToGuest(interpreter, methodHandle(m, cls,
                                           sym == "_class_getClassMethod"));
        r.handled = true;
        return r;
    }
    }  // and on into case 69
    case 69: {
    // One argument's type, or the return type, copied into the caller's
    // buffer and NUL-padded to its length, which is the runtime's own
    // contract for these two.
    if (sym == "_method_getArgumentType" || sym == "_method_getReturnType") {
        const bool ret_type = sym == "_method_getReturnType";
        Method m = (Method)opaqueFor(cpu.r[0]);
        const uint32_t index = ret_type ? 0 : cpu.r[1];
        const uint32_t dst = ret_type ? cpu.r[1] : cpu.r[2];
        const uint32_t len = ret_type ? cpu.r[2] : cpu.r[3];
        if (dst && len && memory_.regionEnd(dst) >= static_cast<uint64_t>(dst) + len) {
            std::vector<char> buf(len, 0);
            const std::vector<std::string> types =
                encodedTypes(typesTheGuestReads((const void*)m).c_str());
            const size_t at = ret_type ? 0 : static_cast<size_t>(index) + 1;
            if (at < types.size()) strncpy(buf.data(), types[at].c_str(), len);
            memory_.writeBytes(dst, buf.data(), len);
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    // The same types as strings the caller frees: copied into the guest's
    // malloc heap, since free() is what it will hand them to.
    if (sym == "_method_copyArgumentType" || sym == "_method_copyReturnType") {
        Method m = (Method)opaqueFor(cpu.r[0]);
        const std::vector<std::string> types =
            encodedTypes(typesTheGuestReads((const void*)m).c_str());
        const size_t at =
            sym == "_method_copyReturnType" ? 0 : static_cast<size_t>(cpu.r[1]) + 1;
        uint32_t out = 0;
        if (at < types.size()) {
            const size_t n = types[at].size() + 1;
            if ((out = libc_.heap().alloc(static_cast<uint32_t>(n))))
                memory_.writeBytes(out, types[at].c_str(), n);
        }
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    if (sym == "_method_getName" || sym == "_method_getTypeEncoding" ||
        sym == "_method_getNumberOfArguments") {
        Method m = (Method)opaqueFor(cpu.r[0]);
        uint32_t v = 0;
        if (m) {
            if (sym == "_method_getName") {
                v = guestSelector(sel_getName(method_getName(m)));
            } else if (sym == "_method_getTypeEncoding") {
                const std::string s = typesTheGuestReads((const void*)m);
                v = s.empty() ? 0u : guestCString(s.c_str());
            } else {
                v = method_getNumberOfArguments(m);
            }
        }
        returnToGuest(interpreter, v);
        r.handled = true;
        return r;
    }
    }  // and on into case 70
    // The ivar layout strings, which describe which words of an instance the
    // collector would scan. There is no collector here, and every caller of
    // these compares the answer against null before using it -- so null, which
    // is also what the runtime returns for a class with no strong ivars.
    case 70: {
    if (sym == "_class_getIvarLayout" || sym == "_class_getWeakIvarLayout") {
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 71
    // The guest's own @throw, which reaches here because the compiler emits a
    // call rather than an unwind.
    //
    // It cannot be made to work, and this is about saying so usefully. The
    // guest's @catch is its own unwinder's -- _Unwind_RaiseException and
    // __gxx_personality_v0, imported and not bridged either -- so there is no
    // arrangement in which the guest catches this. Rethrowing it natively is
    // worse than not: the frames between here and the guest's caller are
    // recompiled C compiled without unwind tables, so the unwinder would walk
    // off the end of them rather than into a handler.
    //
    // So the thread stops, which is what an uncaught exception does anyway --
    // but named. Unbridged this printed "no bridge for _objc_exception_throw",
    // which says nothing about what the guest was complaining about; the
    // exception's own name and reason are the whole content of the report.
    // _objc_exception_throw and _objc_exception_rethrow are the libc bridge's,
    // beside the unwinder that carries them: an ObjC exception is raised
    // through the same SjLj frame list a C++ one is, and the guest's @catch is
    // reached by the same driver. Handled here until there was a personality
    // routine to find the landing pad with, which is what made it uncatchable.
    // The keychain, answered out of this guest's own store; see it above for
    // what it is, where it lives, and the save a guest lost to the
    // empty one that was here before. In a process that is the guest's own it
    // is the system's instead: see setGuestKeychain.
    //
    // All four entry points, because a wrapper of this era uses all four: it
    // asks whether the item is there, adds it when it is not, updates it when
    // it is, and deletes it when the app is reset. The prefix catches anything
    // else the header has as well -- SecItemCopyMatching and SecItemAdd are the
    // only two that hand a result back by pointer, so the rest fall through to
    // an honest "not found" rather than to a missing symbol.
    case 71: {
    // A pair of keys, which may ask to be kept in the keychain; see
    // Ios32KeychainMakePair. The system makes and keeps it for a guest that
    // has the system's.
    if (sym == "_SecKeyGeneratePair") {
        SecKeyRef open = nullptr, secret = nullptr;
        int32_t status = kIos32SecParam;
        id params = (id)objectFor(cpu.r[0]);
        const uint32_t places[2] = {cpu.r[1], cpu.r[2]};
        @autoreleasepool {
            if (!system_keychain_ && [params isKindOfClass:[NSDictionary class]]) {
                @synchronized(g_guest_keychain) {
                    status = Ios32KeychainMakePair(params, &open, &secret);
                }
            }
#if TARGET_OS_IPHONE
            if (system_keychain_ && [params isKindOfClass:[NSDictionary class]]) {
                NSDictionary* asked = Ios32KeychainForSystem(params);
                status = callOutsideTheBridge(*this, true, [&] {
                    return SecKeyGeneratePair((CFDictionaryRef)asked, &open, &secret);
                });
            }
#endif
        }
        SecKeyRef const made[2] = {open, secret};
        for (int i = 0; i < 2; ++i) {
            if (places[i]) memory_.write<uint32_t>(places[i], 0);
            if (!made[i]) continue;
            if (!places[i]) {
                CFRelease(made[i]);
                continue;
            }
            // Made for the caller, who releases it; see below.
            guestTookReference((id)made[i]);
            memory_.write<uint32_t>(places[i], handleFor((void*)made[i]));
        }
        returnToGuest(interpreter, static_cast<uint32_t>(status));
        r.handled = true;
        return r;
    }
    if (sym.compare(0, 8, "_SecItem") == 0) {
        const bool copying = sym == "_SecItemCopyMatching";
        const bool adding = sym == "_SecItemAdd";
        const bool updating = sym == "_SecItemUpdate";
        const bool deleting = sym == "_SecItemDelete";
        // An item added hands its result back by pointer where it is asked to,
        // and nil is written first: the caller releases whatever it finds. A
        // copy that finds nothing leaves the slot alone, as an iPhone 5's does
        // (devprobe's fw.out.keychain-copy). SecItemUpdate's second argument is
        // a dictionary and not a place to write.
        if (adding && cpu.r[1]) memory_.write<uint32_t>(cpu.r[1], 0);
        if (system_keychain_ && (copying || adding || updating || deleting)) {
            const uint32_t answer_at = copying || adding ? cpu.r[1] : 0;
            const void* answer = nullptr;
            int32_t status = kIos32SecParam;
            @autoreleasepool {
                const Keychain& system = *system_keychain_;
                NSDictionary* query = Ios32KeychainForSystem((id)objectFor(cpu.r[0]));
                NSDictionary* changes =
                    updating ? Ios32KeychainForSystem((id)objectFor(cpu.r[1])) : nil;
                if (query && (changes || !updating)) {
                    // Another process answers, and may ask the person first.
                    status = callOutsideTheBridge(*this, true, [&] {
                        const void** result = answer_at ? &answer : nullptr;
                        return copying    ? system.copy(query, result)
                               : adding   ? system.add(query, result)
                               : updating ? system.update(query, changes)
                                          : system.remove(query);
                    });
                }
                if (status != kIos32SecSuccess && status != kIos32SecItemNotFound &&
                    status != kIos32SecDuplicateItem) {
                    NSLog(@"ios32: the keychain answered %s with %d%@", sym.c_str() + 1, status,
                          query[@"agrp"] ? [NSString stringWithFormat:@" (group %@)", query[@"agrp"]]
                                         : @"");
                }
            }
            if (answer) {
                // The reference is the caller's already; see below.
                guestTookReference((id)answer);
                memory_.write<uint32_t>(answer_at, handleFor((void*)answer));
            }
            returnToGuest(interpreter, static_cast<uint32_t>(status));
            r.handled = true;
            return r;
        }
        // No container of this guest's own: the macOS harness, or a container
        // that could not be made. Both keep what every guest had before this --
        // a store that is empty and stays empty -- because a store this side
        // cannot write is worse than one the wrapper already knows how to meet.
        if (!Ios32GuestKeychainAvailable()) {
            returnToGuest(interpreter, adding ? 0u
                                         : static_cast<uint32_t>(kIos32SecItemNotFound));
            r.handled = true;
            return r;
        }
        id query = (id)objectFor(cpu.r[0]);
        int32_t status = kIos32SecParam;
        id result = nil;
        if ([query isKindOfClass:[NSDictionary class]]) {
            @synchronized(g_guest_keychain) {
                if (copying) {
                    status = Ios32KeychainCopy(query, &result);
                } else if (adding) {
                    status = Ios32KeychainAdd(query, &result);
                } else if (updating) {
                    id changes = (id)objectFor(cpu.r[1]);
                    status = [changes isKindOfClass:[NSDictionary class]]
                                 ? Ios32KeychainUpdate(query, changes)
                                 : kIos32SecParam;
                } else if (deleting) {
                    status = Ios32KeychainDelete(query);
                } else {
                    status = kIos32SecItemNotFound;
                }
            }
        }
        if (result && (copying || adding) && cpu.r[1]) {
            // The Create rule: what comes back through the pointer is the
            // caller's, and every one of these wrappers releases it. The
            // reference minted here is the one the handle table's own retain
            // would otherwise be, so that the guest's release balances the
            // table rather than emptying it -- see guestTookReference, and
            // handleFor for why an entry that outlives its object is the one
            // outcome worth spending a small dictionary to avoid.
            [result retain];
            guestTookReference(result);
            memory_.write<uint32_t>(cpu.r[1], handleFor((void*)result));
        }
        returnToGuest(interpreter, static_cast<uint32_t>(status));
        r.handled = true;
        return r;
    }
    }  // and on into case 72
    // Shared web credentials, which are the Safari password autofill store.
    //
    // Both of these need com.apple.developer.associated-domains and a
    // apple-app-site-association file served by the domain, and without the
    // entitlement the real API does not fail quietly -- it calls the
    // completion handler with an error. So does this, which is not a stand-in
    // for the API's behaviour but the API's behaviour: this process has no
    // such entitlement and could not honestly claim one, since the domain
    // would be claimed for every app the emulator runs rather than for the
    // one that asked.
    //
    // The handler matters more than the answer. A guest can call the
    // request form while filling its login form and wait on the block; an
    // unbridged import stops the thread that called it and the form never
    // becomes usable, which is the same screen as a failure that is never
    // reported.
    case 72: {
    if (sym == "_SecAddSharedWebCredential" ||
        sym == "_SecRequestSharedWebCredential") {
        // Add takes (fqdn, account, password, handler); Request takes
        // (fqdn, account, handler).
        const bool adding = sym == "_SecAddSharedWebCredential";
        const uint32_t block = adding ? cpu.r[3] : cpu.r[2];
        if (block) {
            constexpr int32_t kErrSecMissingEntitlement = -34018;
            NSError* why = [NSError errorWithDomain:@"NSOSStatusErrorDomain"
                                               code:kErrSecMissingEntitlement
                                           userInfo:nil];
            const uint32_t invoke = blockInvokeOf(block);
            std::string failed;
            // Called straight rather than queued: the API's own handler runs
            // asynchronously, but a guest that waits on this one is waiting
            // inside a callback the queue cannot drain, and answering now is
            // the difference between a form that says "not available" and a
            // form that never responds.
            std::vector<uint32_t> args{block};
            if (!adding) args.push_back(0);  // the credential array, which is none
            args.push_back(handleFor((void*)why));
            if (invoke) callGuestPointer(invoke, args, {}, nullptr, &failed);
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 73
    case 73: {
    if (sym == "_pthread_create") {
        uint32_t out = cpu.r[0], start = cpu.r[2], arg = cpu.r[3];
        // Joinable unless its attribute says detached: somebody is owed its
        // exit value until it is joined or detached, and its pthread_t is
        // its own until then. See GuestThread::joinable.
        LibcBridge::SchedAttr made_with;
        const bool detached = cpu.r[1] && libc_.schedAttr(cpu.r[1], &made_with) &&
                              made_with.detach == 2 /* PTHREAD_CREATE_DETACHED */;
        uint32_t id = createThread(start, arg, 0, !detached);
        if (!id) {
            // Said, because a refusal here leaves no other trace at all. The
            // guest is handed EAGAIN and what it makes of that is its own
            // business: CRI's servers simply stayed parked and the scene never
            // changed, which is the failure kMaxGuestThreads' own comment
            // describes, and it took a reading of that comment rather than a
            // line in the log to find. Bounded, with the count that caused it
            // and where it was asked from.
            size_t live = 0;
            for (const GuestThread& t : threads_)
                if (t.countsAsGuestThread()) ++live;
            static uint32_t refused = 0;
            if (++refused <= 8) {
                NSLog(@"ios32: pthread_create refused: %zu of %zu guest threads "
                      @"are live and none of the slots is free, so the thread "
                      @"that would have started %#x gets EAGAIN (asked for "
                      @"from %#x)",
                      live, kMaxGuestThreads, start, cpu.lr() & ~1u);
            }
        }
        if (out && id) memory_.write<uint32_t>(out, id);
        if (id) {
            // The scheduling it is made with: the attribute's, where the
            // attribute says to use its own, and otherwise its maker's, which
            // is what PTHREAD_INHERIT_SCHED -- an attribute's default, and
            // the whole of a null one -- means. A thread made above its
            // maker at a real-time priority has the core at once, and its
            // maker goes on when it first waits; see setThreadSched. A
            // thread that only inherits is level with its maker and is not
            // waited for.
            int32_t policy = current_thread_ ? current_thread_->sched_policy
                                             : main_sched_policy_;
            int32_t priority = current_thread_ ? current_thread_->sched_priority
                                               : main_sched_priority_;
            LibcBridge::SchedAttr attr;
            if (cpu.r[1] && libc_.schedAttr(cpu.r[1], &attr) &&
                attr.inherit == 2 /* PTHREAD_EXPLICIT_SCHED */) {
                policy = attr.policy;
                priority = attr.priority;
            }
            if (policy != 1 /* SCHED_OTHER */ || priority != 31)
                setThreadSched(interpreter, id, policy, priority);
        }
        returnToGuest(interpreter, id ? 0u : 11u /* EAGAIN */);
        r.handled = true;
        return r;
    }
    }  // and on into case 74
    // libdispatch, on the main context and the guest's own threads.
    //
    // A queue here is a token and a place in one FIFO, drained from the pump;
    // see runQueuedBlocks for why it cannot be a host queue. The one exception
    // is the *global* queues -- see _dispatch_async, which starts a guest
    // thread for those, because a concurrent queue is the one kind whose
    // blocks are entitled never to return.
    case 74: {
    if (sym.compare(0, 10, "_dispatch_") == 0) {
        if (sym == "_dispatch_queue_create" ||
            sym == "_dispatch_queue_create_with_target$V2") {
            // (label, attr[, target]). The target is kept as
            // dispatch_set_target_queue's is: it says which thread the work
            // is (targetsMainQueue) and whose suspend holds it back
            // (queueSuspended). An attribute made initially inactive gives a
            // queue that is suspended until dispatch_activate.
            const uint32_t q = makeQueue(guestString(cpu.r[0]).c_str());
            if (q && sym == "_dispatch_queue_create_with_target$V2" && cpu.r[2] &&
                cpu.r[2] != q)
                queue_targets_[q] = cpu.r[2];
            if (q && inactive_attrs_.count(cpu.r[1])) {
                inactive_queues_.insert(q);
                ++queue_suspends_[q];
            }
            returnToGuest(interpreter, q);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_get_global_queue") {
            // One per priority, made on demand. The priority itself is
            // ignored -- a block on one runs on a guest thread like any
            // other, and none is put ahead of another -- but two queues have
            // to stay two, because a guest comparing them expects them to
            // differ.
            uint32_t& q = global_queues_[static_cast<int32_t>(cpu.r[0])];
            if (!q) q = makeQueue("global");
            returnToGuest(interpreter, q);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_get_current_queue") {
            returnToGuest(interpreter, currentQueue() ? currentQueue() : main_queue_);
            r.handled = true;
            return r;
        }
        // The label a queue was created under, as a C string in guest memory.
        //
        // Five apps read it, and what they read it for is identity: the idiom
        // of this era is to compare the current queue's label against a known
        // one to decide "am I on my own queue?". So the label has to be the
        // one makeQueue was given, and the two the guest never named have to
        // be what the real library calls them -- a guest comparing against
        // "com.apple.main-thread" is asking whether it is on the main thread,
        // and an answer of "unlabelled" would tell it no wherever it was.
        if (sym == "_dispatch_queue_get_label") {
            // A null queue is DISPATCH_CURRENT_QUEUE_LABEL, which asks about
            // the queue the caller is running on.
            uint32_t q = cpu.r[0];
            if (!q) q = currentQueue() ? currentQueue() : main_queue_;
            const char* label = "com.apple.root.default-qos";
            if (q == main_queue_ || !q) {
                label = "com.apple.main-thread";
            } else if (!isGlobalQueue(q)) {
                auto it = queue_labels_.find(q);
                // An address that is not a queue at all. The real one answers
                // the empty string for a queue created without a label, and
                // that is the honest answer here too: this side does not know
                // what it is, and an invented name is one a guest could match
                // against its own by accident.
                label = it == queue_labels_.end() ? "" : it->second.c_str();
                if (it != queue_labels_.end() && it->second == "unlabelled") label = "";
            }
            returnToGuest(interpreter, guestCString(label));
            r.handled = true;
            return r;
        }
        // A key and a value hung on a queue, and the lookup that reads them
        // back. Guests use the pair the way everything of this
        // era does: set a known key on a private queue, and ask for it later
        // to find out whether the code is running on that queue -- which is
        // the sanctioned replacement for dispatch_get_current_queue.
        if (sym == "_dispatch_queue_set_specific") {
            // (queue, key, context, destructor). The destructor is dropped,
            // and that is a decision rather than an omission: it runs when a
            // value is replaced or when the queue is destroyed, and no queue
            // here is ever destroyed -- the FIFO is this bridge's and outlives
            // every reference the guest holds, which is the same reason
            // dispatch_release does nothing. Neither app replaces a value.
            const uint32_t q = cpu.r[0], key = cpu.r[1], context = cpu.r[2];
            if (q && key) queue_specifics_[q][key] = context;
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_get_specific") {
            // The current queue's value for this key, or the first one up its
            // target chain that has one, which is how the real one answers.
            //
            // Outside any queue the real one answers NULL, and so does this:
            // currentQueue() is 0 except inside a queue's block, and a guest
            // asking "am I on my queue?" from its own main-thread code must be
            // told no.
            // And up the target chain, as the real one walks it, now that
            // dispatch_set_target_queue is recorded.
            const uint32_t key = cpu.r[0];
            uint32_t value = 0;
            uint32_t at = currentQueue();
            for (int i = 0; key && at && i < 16 && !value; ++i) {
                auto q = queue_specifics_.find(at);
                if (q != queue_specifics_.end()) {
                    auto k = q->second.find(key);
                    if (k != q->second.end()) value = k->second;
                }
                auto t = queue_targets_.find(at);
                at = t == queue_targets_.end() ? 0 : t->second;
            }
            returnToGuest(interpreter, value);
            r.handled = true;
            return r;
        }
        // dispatch_apply(iterations, queue, block), which runs the block once
        // per index and does not return until every one of them has finished.
        //
        // So it is a loop here, and the loop is the whole of it: the promise
        // the call makes is that all the work is done when it returns, and
        // the simplest way to keep that promise is to do the work now, on the
        // caller. What is lost is the parallelism, which a guest of the day
        // seldom had more than a second core for. What must not be lost is
        // the promise, and a version that queued
        // the iterations and returned would break it: a caller can read
        // the array the block filled in on the next instruction.
        //
        // The queue's other work is deliberately not drained first, unlike
        // dispatch_sync's. dispatch_apply is passed a *concurrent* queue by
        // everything that calls it, and on one of those its iterations are not
        // ordered behind anything already there.
        if (sym == "_dispatch_apply") {
            const uint32_t iterations = cpu.r[0], queue = cpu.r[1];
            uint32_t block = cpu.r[2];
            const uint32_t end = memory_.regionEnd(block);
            const uint32_t invoke =
                block && end > block && end - block >= kGuestBlockHeader
                    ? memory_.read<uint32_t>(block + 12)
                    : 0;
            if (!invoke) {
                r.error = "dispatch_apply: the block has no invoke in mapped memory";
                return r;
            }
            const uint32_t was = current_queue_;
            current_queue_ = queue;
            std::string why;
            bool ok = true;
            for (uint32_t i = 0; i < iterations && ok; ++i) {
                // The literal and then the index: a dispatch_apply block is
                // `void (^)(size_t)`, so its invoke takes one argument after
                // the literal itself.
                ok = callGuest(invoke, {block, i}, {}, nullptr, &why);
            }
            current_queue_ = was;
            if (!ok) {
                r.error = "dispatch_apply: " + why;
                return r;
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_async" || sym == "_dispatch_barrier_async") {
            // The block is copied because dispatch_async copies: the literal
            // was built in a frame that is about to go, and the compiler emits
            // no copy of its own in front of a call that promises one.
            //
            // A barrier is the same call here: the queues are one FIFO on one
            // context, so everything already behaves as if every block were a
            // barrier -- which is also what the real library does with one on
            // a queue that is not its own concurrent queue.
            //
            // And held, as libdispatch holds its copy: one reference, the
            // queue's, given back once the block has run -- which is where an
            // object only the block still held is freed on a device. A heap
            // block the guest copied itself gains that reference rather than
            // being copied again. See QueuedBlock::owned.
            bool held = false;
            const uint32_t copy = retainGuestBlock(cpu.r[1], false, &held);
            if (copy) startAsyncBlock(cpu.r[0], copy, held);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_sync" || sym == "_dispatch_barrier_sync") {
            // A queue the main thread runs, asked from any other thread: the
            // queue's work and the block are the main thread's, as they are on
            // a device, and this thread waits for them. Drained here instead,
            // the FIFO's other blocks ran on the asking thread -- a browser's
            // deferred initialisation, aimed at the main thread, ran on a
            // worker that sync'd onto the same queue, and faulted on the
            // notification service only the main thread has. The block is the
            // caller's own literal, alive for as long as this call waits.
            const uint32_t q = cpu.r[0], blk = cpu.r[1];
            if ((q == main_queue_ || targetsMainQueue(q)) && !pthread_main_np()) {
                ObjCBridge* self_ = this;
                runOnMainThread(^{
                    GuestTurn turn(*self_, -1.0);
                    // And the bridge, as every other taker of the turn takes
                    // it: runQueue walks and erases queued_blocks_, and a
                    // guest thread with a host thread of its own pushes onto
                    // it from its dispatch_async trap holding the section and
                    // not the turn. Erased here without it, the deque was
                    // torn under the push and the launcher died in free()
                    // inside deque::erase, with one thread posting to the main
                    // queue in a loop and another sync'd onto it.
                    BridgeSection section(*self_);
                    self_->runQueue(q);
                    self_->callGuestBlock(q, blk);
                });
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            // Everything that queue is already owed first: a sync block is the
            // last of its work, not a jump to the front of it. No copy -- the
            // block cannot outlive a call that has not returned.
            runQueue(cpu.r[0]);
            callGuestBlock(cpu.r[0], cpu.r[1]);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // Groups.
        //
        // A group counts work that has been handed out and tells you when the
        // count reaches zero. Here every queue is one FIFO drained from the
        // pump, so what a group holds is a count and a list of blocks to run
        // when it empties -- and the count is a guest cell of this side's
        // making, the same shape a semaphore's is.
        //
        // A guest can use one to fan a screen's images out and gather them,
        // and unbridged the whole fan-out was declined: blocks that
        // never ran on a screen that then had nothing to show.
        if (sym == "_dispatch_group_create") {
            const uint32_t g = allocGuest(8);
            if (g) {
                memory_.write<uint32_t>(g, 0);      // outstanding
                memory_.write<uint32_t>(g + 4, 0);  // reserved
                dispatch_groups_.insert(g);
            }
            returnToGuest(interpreter, g);
            r.handled = true;
            return r;
        }
