// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: CFRunLoop sources and observers, CFNotificationCenter, CFBinaryHeap, Security, and the NS path functions.
    // How wide one type in an encoding is, and where the next one starts.
    //
    // The host's own NSGetSizeAndAlignment would answer for *this* address
    // space -- eight bytes for an `@`, eight for a `d` that is really a
    // CGFloat -- and every one of those numbers is wrong for the guest that
    // asked. What a guest does with the answer is walk its own structures, so
    // the widths have to be its own. This side already knows them: it is the
    // same flattening that decides how a struct argument is passed, asked for
    // the guest half of the pair.
    //
    // The return is a pointer *into the guest's own string*, which is what
    // makes the caller's loop terminate: it advances typePtr with what comes
    // back until it reaches the NUL. So it is the guest address plus however
    // far the walk got, and never a host address.
    case 84: {
    if (sym == "__NSGetSizeAndAlignment" || sym == "_NSGetSizeAndAlignment") {
        const uint32_t type_at = cpu.r[0];
        const uint32_t size_at = cpu.r[1], align_at = cpu.r[2];
        const std::string enc = guestString(type_at);
        uint32_t size = 0, align = 1;
        // Nothing this can read is nothing this will claim a width for. Zero
        // is what the host's own answers for an unparseable type, and leaving
        // the pointer where it started stops the caller's loop rather than
        // spinning it.
        const char* p = guestTypeExtent(enc.c_str(), &size, &align);
        if (!p) {
            p = enc.c_str();
            size = 0;
            align = 1;
        }
        if (size_at && memory_.regionEnd(size_at) >= static_cast<uint64_t>(size_at) + 4) {
            memory_.write<uint32_t>(size_at, size);
        }
        if (align_at && memory_.regionEnd(align_at) >= static_cast<uint64_t>(align_at) + 4) {
            memory_.write<uint32_t>(align_at, align);
        }
        returnToGuest(interpreter,
                      type_at + static_cast<uint32_t>(p - enc.c_str()));
        r.handled = true;
        return r;
    }
    }  // and on into case 85

    // ---- CoreFoundation's callbacks, which are guest code
    //
    // Each of these takes a function or a block the guest wrote and arranges
    // for a framework to call it. The generator cannot have any of them: what
    // it would pass on is a guest address where the host expects one of its
    // own, and the first call would be a jump into this process's own memory
    // at whatever the guest's code happens to be numbered.

    // A run-loop source the guest signals and the run loop performs. Four of
    // the nine callbacks are wired: perform, which is the source's whole
    // purpose; schedule and cancel, which an app uses to know which loops it
    // is on; and release, which CoreFoundation calls when the source is
    // deallocated and which enters the guest's own (see guest_info_hold.h, and
    // ledgerIsWholeFor for how a source the guest let go of comes to be
    // deallocated). The guest's retain is entered here, as CoreFoundation
    // enters it when it makes the source. copyDescription, equal and hash are
    // left null, which CoreFoundation reads as "the info pointer is the
    // identity", and that is exactly true here -- there is one record per
    // source and it outlives the source.
    case 85: {
    if (sym == "_CFRunLoopSourceCreate") {
        cpu.r[0] = 0;  // the allocator, which is always the default here
        const CFIndex order = static_cast<int32_t>(cpu.r[1]);
        const uint32_t ctx = cpu.r[2];
        if (!ctx || static_cast<uint64_t>(ctx) + 40 > memory_.regionEnd(ctx)) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        const GuestCFContext words = guestCFContextAt(memory_, ctx);
        run_loop_sources_.push_back({this, words.info,
                                     memory_.read<uint32_t>(ctx + 36),
                                     memory_.read<uint32_t>(ctx + 28),
                                     memory_.read<uint32_t>(ctx + 32), {}});
        GuestRunLoopSource* rec = &run_loop_sources_.back();
        rec->hold.take(words);
        retainGuestInfoFirst(rec);
        CFRunLoopSourceContext host{};
        host.version = 0;
        host.info = rec;
        host.release = rec->hold.release ? &releaseGuestInfo<GuestRunLoopSource> : nullptr;
        host.perform = &GuestRunLoopSource::performGuest;
        // The loop and the mode are this side's objects, and the guest is
        // given its words for them: the loop's is the one CFRunLoopGetCurrent
        // answers on the loop's thread, and the mode's the one in the cell of
        // the constant the guest imported. Both were zero once. A guest keeps
        // the loop its schedule callback is given, and after
        // CFRunLoopSourceSignal wakes that loop with CFRunLoopWakeUp -- where
        // it has one. Given none it woke nothing, and a signal alone does not
        // wake a loop: the source was performed the next time something else
        // did, which for a thread inside CFRunLoopRun with nothing else on
        // its loop is never. IOS32_SOURCE_LOOP=0 passes the zeroes again.
        host.schedule = [](void* info, CFRunLoopRef rl, CFStringRef mode) {
            auto* s = static_cast<GuestRunLoopSource*>(info);
            if (!s->schedule) return;
            std::string why;
            const bool words = sourceLoopWords();
            const uint32_t rl_word = words ? s->bridge->handleFor((void*)rl) : 0;
            const uint32_t mode_word = words ? s->bridge->handleFor((void*)mode) : 0;
            s->bridge->callGuestPointer(s->schedule, {s->info, rl_word, mode_word}, {},
                                        nullptr, &why);
        };
        // The word schedule was given for the same loop: a guest compares the
        // two before it lets go of what it kept. Looked up and not made. The
        // loop has one already -- the guest named it to add the source -- and
        // CoreFoundation also cancels the sources of a loop it is
        // deallocating, which is no place to take the table's references to
        // it.
        host.cancel = [](void* info, CFRunLoopRef rl, CFStringRef mode) {
            auto* s = static_cast<GuestRunLoopSource*>(info);
            if (!s->cancel) return;
            std::string why;
            const uint32_t rl_word = sourceLoopWords() ? s->bridge->existingHandleFor(rl) : 0;
            const uint32_t mode_word = rl_word ? s->bridge->handleFor((void*)mode) : 0;
            s->bridge->callGuestPointer(s->cancel, {s->info, rl_word, mode_word}, {}, nullptr,
                                        &why);
        };
        returnToGuest(interpreter,
                      handleFor((void*)CFRunLoopSourceCreate(nullptr, order, &host)));
        r.handled = true;
        return r;
    }
    }  // and on into case 86
    // A block to run on a loop the next time it turns. The wrapper is what
    // makes it work: CoreFoundation is handed a host block, and what that
    // block does is enter the guest's.
    case 86: {
    if (sym == "_CFRunLoopPerformBlock") {
        auto loop = (CFRunLoopRef)objectFor(cpu.r[0]);
        auto mode = (CFStringRef)objectFor(cpu.r[1]);
        const uint32_t block = cpu.r[2];
        if (loop && block) {
            const uint32_t invoke = blockInvokeOf(block);
            // Copied to the heap, because the loop will run it after this
            // call has returned and a stack literal is gone by then; and held
            // until it has, the loop running it once. The reference goes
            // back at the pump. See block_counts.mm.
            bool held = false;
            const uint32_t kept = retainGuestBlock(block, false, &held);
            ObjCBridge* self = this;
            const uint64_t session = serial_;
            CFRunLoopPerformBlock(loop, mode ? (CFTypeRef)mode : kCFRunLoopDefaultMode, ^{
                std::string why;
                self->callGuestPointer(invoke, {kept}, {}, nullptr, &why);
                if (held) ObjCBridge::releaseGuestBlockLaterIn(self, session, kept);
            });
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 87
    // An observer, told what the loop is about to do. Same wrapper, with the
    // two arguments the handler takes.
    case 87: {
    if (sym == "_CFRunLoopObserverCreateWithHandler") {
        cpu.r[0] = 0;  // allocator
        const CFOptionFlags activities = cpu.r[1];
        const Boolean repeats = cpu.r[2] != 0;
        const CFIndex order = static_cast<int32_t>(cpu.r[3]);
        const uint32_t block = memory_.read<uint32_t>(cpu.sp());
        if (!block) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        const uint32_t invoke = blockInvokeOf(block);
        // Held for good: the observer calls it until it goes, and nothing
        // here hears of that.
        const uint32_t kept = retainGuestBlock(block);
        ObjCBridge* self = this;
        CFRunLoopObserverRef made = CFRunLoopObserverCreateWithHandler(
            nullptr, activities, repeats, order,
            ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
                // Nothing to tell once the session is over. The observer is
                // still on the main run loop -- the guest never removed it --
                // and the next launch's boot turns that loop while the window
                // this session's handles live in is being reserved again:
                // a guest's observer took the launcher down there, reading a
                // handle of a finished session.
                if (self->shut_down_ || self->died_) return;
                std::string why;
                self->callGuestPointer(invoke,
                                {kept, self->handleFor((void*)observer),
                                 static_cast<uint32_t>(activity)},
                                {}, nullptr, &why);
            });
        returnToGuest(interpreter, handleFor((void*)made));
        r.handled = true;
        return r;
    }
    }  // and on into case 88
    // Every key and value in a dictionary, through a function the guest wrote.
    // Walked here rather than handed to CFDictionaryApplyFunction, because
    // what that would call is a guest address: the members are taken first and
    // then the guest is entered once per pair, which is the same order and the
    // same count.
    case 88: {
    if (sym == "_CFDictionaryApplyFunction") {
        auto d = (CFDictionaryRef)objectFor(cpu.r[0]);
        const uint32_t applier = cpu.r[1], context = cpu.r[2];
        const CFIndex n = d ? CFDictionaryGetCount(d) : 0;
        if (d && applier && n > 0 && n < (1 << 20)) {
            std::vector<const void*> keys(static_cast<size_t>(n));
            std::vector<const void*> values(static_cast<size_t>(n));
            CFDictionaryGetKeysAndValues(d, keys.data(), values.data());
            // Each side as it went in: a plain one is the guest's own word.
            const bool plain_keys = holdsPlainKeys(d), plain_values = holdsPlainPointers(d);
            auto word = [&](bool plain, const void* p) -> uint32_t {
                if (plain) return containerWord(p);
                return p ? handleFor(const_cast<void*>(p)) : 0;
            };
            for (CFIndex i = 0; i < n; ++i) {
                std::string why;
                if (!callGuestPointer(applier,
                               {word(plain_keys, keys[i]), word(plain_values, values[i]), context},
                               {}, nullptr, &why)) {
                    r.error = "CFDictionaryApplyFunction: " + why;
                    return r;
                }
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 89

    // A Darwin notification, which is how one process hears about another --
    // and, in an app of this age, how a library hears about the screen locking
    // or the volume changing. The callback is a guest function, so what
    // CoreFoundation is given is a record of this side's that knows how to
    // enter it, and that record is also the observer pointer -- which is what
    // makes removing it possible without a second table.
    case 89: {
    if (sym == "_CFNotificationCenterAddObserver") {
        auto center = (CFNotificationCenterRef)objectFor(cpu.r[0]);
        const uint32_t observer = cpu.r[1], callback = cpu.r[2];
        auto name = (CFStringRef)objectFor(cpu.r[3]);
        auto object = (const void*)objectFor(memory_.read<uint32_t>(cpu.sp()));
        const auto behaviour = static_cast<CFNotificationSuspensionBehavior>(
            memory_.read<uint32_t>(cpu.sp() + 4));
        if (center && callback) {
            notification_observers_.push_back({this, observer, callback});
            CFNotificationCenterAddObserver(
                center, &notification_observers_.back(),
                [](CFNotificationCenterRef c, void* info, CFNotificationName n,
                   const void* obj, CFDictionaryRef userInfo) {
                    auto* o = static_cast<GuestNotificationObserver*>(info);
                    // Cleared when the guest removed it; the record stays
                    // because CoreFoundation may still be holding it.
                    if (!o->callback) return;
                    std::string why;
                    ObjCBridge* b = o->bridge;
                    o->bridge->callGuestPointer(
                        o->callback,
                        {b->handleFor((void*)c), o->observer,
                         b->handleFor((void*)n),
                         obj ? b->handleFor(const_cast<void*>(obj)) : 0u,
                         userInfo ? b->handleFor((void*)userInfo) : 0u},
                        {}, nullptr, &why);
                    static std::atomic<uint32_t> said{0};
                    if (!why.empty() && said.fetch_add(1, std::memory_order_relaxed) < 8)
                        NSLog(@"ios32: a CFNotificationCenter callback FAILED: %s", why.c_str());
                },
                name, object, behaviour);
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 90
    case 90: {
    if (sym == "_CFNotificationCenterRemoveObserver" ||
        sym == "_CFNotificationCenterRemoveEveryObserver") {
        auto center = (CFNotificationCenterRef)objectFor(cpu.r[0]);
        const uint32_t observer = cpu.r[1];
        for (auto& o : notification_observers_) {
            if (o.observer != observer) continue;
            if (!center) break;
            if (sym == "_CFNotificationCenterRemoveEveryObserver") {
                CFNotificationCenterRemoveEveryObserver(center, &o);
            } else {
                CFNotificationCenterRemoveObserver(
                    center, &o, (CFNotificationName)objectFor(cpu.r[2]),
                    (const void*)objectFor(cpu.r[3]));
            }
            // The record stays. CoreFoundation may still be inside the
            // callback on another thread, and freeing what it is holding as
            // the observer pointer to reclaim three words is not a trade.
            o.callback = 0;
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 91

    // A binary heap the guest orders itself. Its members are the guest's own
    // words -- whatever it added, which for these apps is a handle -- and
    // nothing but the comparator ever looks inside one, so they travel as
    // themselves rather than as host pointers. retain, release and
    // copyDescription are left null, which is what a heap of plain words
    // wants.
    case 91: {
    if (sym == "_CFBinaryHeapCreate") {
        const CFIndex capacity = static_cast<int32_t>(cpu.r[1]);
        const uint32_t callbacks = cpu.r[2], context = cpu.r[3];
        uint32_t compare = 0, info = 0;
        if (callbacks && memory_.regionEnd(callbacks) >= static_cast<uint64_t>(callbacks) + 20) {
            compare = memory_.read<uint32_t>(callbacks + 16);
        }
        if (context && memory_.regionEnd(context) >= static_cast<uint64_t>(context) + 8) {
            info = memory_.read<uint32_t>(context + 4);
        }
        heap_comparators_.push_back({this, compare, info});
        GuestHeapCompare* rec = &heap_comparators_.back();
        CFBinaryHeapCallBacks cb{};
        cb.version = 0;
        cb.compare = [](const void* a, const void* b, void* ctx) -> CFComparisonResult {
            auto* c = static_cast<GuestHeapCompare*>(ctx);
            if (!c->compare) return kCFCompareEqualTo;
            uint64_t answer = 0;
            std::string why;
            c->bridge->callGuestPointer(c->compare,
                                 {static_cast<uint32_t>((uintptr_t)a),
                                  static_cast<uint32_t>((uintptr_t)b), c->info},
                                 {}, &answer, &why);
            const int32_t v = static_cast<int32_t>(static_cast<uint32_t>(answer));
            return v < 0 ? kCFCompareLessThan
                         : v > 0 ? kCFCompareGreaterThan : kCFCompareEqualTo;
        };
        CFBinaryHeapCompareContext cc{};
        cc.version = 0;
        cc.info = rec;
        // Through the object table rather than the opaque one: a CFBinaryHeap
        // is a CFType like any other, so the rest of its family -- GetCount,
        // RemoveMinimumValue, RemoveAllValues, CFRelease -- is generated and
        // resolves the handle the way every other CF object is resolved.
        // Only the four that touch members are written here.
        returnToGuest(interpreter, handleFor((void*)CFBinaryHeapCreate(nullptr, capacity,
                                                                 &cb, &cc)));
        r.handled = true;
        return r;
    }
    }  // and on into case 92
    case 92: {
    if (sym == "_CFBinaryHeapAddValue" || sym == "_CFBinaryHeapContainsValue" ||
        sym == "_CFBinaryHeapGetMinimum" || sym == "_CFBinaryHeapGetValues" ||
        sym == "_CFBinaryHeapGetMinimumIfPresent" || sym == "_CFBinaryHeapApplyFunction") {
        auto heap = (CFBinaryHeapRef)objectFor(cpu.r[0]);
        if (!heap) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_CFBinaryHeapAddValue") {
            CFBinaryHeapAddValue((CFBinaryHeapRef)heap,
                                 (const void*)(uintptr_t)cpu.r[1]);
            returnToGuest(interpreter, 0);
        } else if (sym == "_CFBinaryHeapContainsValue") {
            returnToGuest(interpreter,
                          CFBinaryHeapContainsValue(
                              heap, (const void*)(uintptr_t)cpu.r[1]) ? 1u : 0u);
        } else if (sym == "_CFBinaryHeapGetMinimum") {
            returnToGuest(interpreter, static_cast<uint32_t>(
                                      (uintptr_t)CFBinaryHeapGetMinimum(heap)));
        } else if (sym == "_CFBinaryHeapApplyFunction") {
            // The guest's applier over each member, as the guest's own word,
            // with its context. Taken out first and then applied: the applier
            // is guest code and may touch the heap, which CFBinaryHeap's own
            // walk would not survive.
            const uint32_t applier = cpu.r[1], context = cpu.r[2];
            const CFIndex n = CFBinaryHeapGetCount(heap);
            if (applier && n > 0 && n < (1 << 20)) {
                std::vector<const void*> members(static_cast<size_t>(n));
                CFBinaryHeapGetValues(heap, members.data());
                for (const void* v : members) {
                    std::string why;
                    if (!callGuestPointer(applier, {static_cast<uint32_t>((uintptr_t)v), context},
                                          {}, nullptr, &why)) {
                        r.error = "a CFBinaryHeap applier: " + why;
                        return r;
                    }
                }
            }
            returnToGuest(interpreter, 0);
        } else if (sym == "_CFBinaryHeapGetMinimumIfPresent") {
            // The value through the guest's pointer, as the guest's own word.
            const void* v = nullptr;
            const Boolean present = CFBinaryHeapGetMinimumIfPresent(heap, &v);
            if (present && cpu.r[1] && memory_.regionEnd(cpu.r[1]) >= static_cast<uint64_t>(cpu.r[1]) + 4)
                memory_.write<uint32_t>(cpu.r[1], static_cast<uint32_t>((uintptr_t)v));
            returnToGuest(interpreter, present ? 1u : 0u);
        } else {
            const uint32_t out = cpu.r[1];
            const CFIndex n = CFBinaryHeapGetCount(heap);
            if (out && n > 0 && n < (1 << 20) &&
                memory_.regionEnd(out) >= out + static_cast<uint64_t>(n) * 4) {
                std::vector<const void*> members(static_cast<size_t>(n));
                CFBinaryHeapGetValues(heap, members.data());
                for (CFIndex i = 0; i < n; ++i) {
                    memory_.write<uint32_t>(out + static_cast<uint32_t>(i) * 4,
                                         static_cast<uint32_t>((uintptr_t)members[i]));
                }
            }
            returnToGuest(interpreter, 0);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 93
    // A private key decrypting, whose plaintext length is in and out through
    // the same four guest bytes -- eight here, which is the refusal. Signing
    // is the same shape: the signature's length is the out-parameter.
    case 93: {
    if (sym == "_SecKeyDecrypt" || sym == "_SecKeyEncrypt" || sym == "_SecKeyRawSign") {
        auto key = (SecKeyRef)objectFor(cpu.r[0]);
        // Read as a key inside Security, whatever it is.
        if (key && tokenKindDiffers(key, SecKeyGetTypeID())) {
            noteWrongKindToken(sym.c_str(), 1, cpu.r[0], key);
            key = nullptr;
        }
        const uint32_t padding = cpu.r[1];
        const uint32_t in = cpu.r[2], in_len = cpu.r[3];
        const uint32_t out = memory_.read<uint32_t>(cpu.sp());
        const uint32_t out_len_at = memory_.read<uint32_t>(cpu.sp() + 4);
        constexpr int32_t kErrSecParam = -50;
        int32_t st = kErrSecParam;
        size_t room = 0;
        if (key && out_len_at &&
            memory_.regionEnd(out_len_at) >= static_cast<uint64_t>(out_len_at) + 4) {
            room = memory_.read<uint32_t>(out_len_at);
            if (memory_.regionEnd(in) >= static_cast<uint64_t>(in) + in_len &&
                memory_.regionEnd(out) >= static_cast<uint64_t>(out) + room) {
#if TARGET_OS_IPHONE
                st = sym == "_SecKeyDecrypt"
                         ? SecKeyDecrypt(key, padding,
                                         static_cast<const uint8_t*>(memory_.host(in)),
                                         in_len,
                                         static_cast<uint8_t*>(memory_.host(out)), &room)
                     : sym == "_SecKeyRawSign"
                         ? SecKeyRawSign(key, padding,
                                         static_cast<const uint8_t*>(memory_.host(in)),
                                         in_len,
                                         static_cast<uint8_t*>(memory_.host(out)), &room)
                         : SecKeyEncrypt(key, padding,
                                         static_cast<const uint8_t*>(memory_.host(in)),
                                         in_len,
                                         static_cast<uint8_t*>(memory_.host(out)), &room);
#else
                // The macOS SDK puts these behind SEC_OS_IPHONE and this half
                // of the harness has no Security to reach. errSecUnimplemented
                // is what a caller reads when the platform does not have the
                // call, which on that host is the truth.
                st = -4;
                room = 0;
#endif
                memory_.write<uint32_t>(out_len_at, static_cast<uint32_t>(room));
            }
        }
        returnToGuest(interpreter, static_cast<uint32_t>(st));
        r.handled = true;
        return r;
    }
    }  // and on into case 94

    // CoreFoundation's three format calls, which are the C spelling of
    // -[NSString stringWithFormat:] and go through the same walk -- see
    // formatWithWords, and the note on formatFromGuestVaList for why a guest
    // va_list is read here rather than handed on. The generator refuses these
    // because they are variadic, which is the one shape a generated call site
    // cannot have.
    case 94: {
    if (sym == "_CFStringCreateWithFormat" ||
        sym == "_CFStringCreateWithFormatAndArguments" ||
        sym == "_CFStringAppendFormat") {
        const bool append = sym == "_CFStringAppendFormat";
        // r0 is the allocator for the two Create forms and the string being
        // appended to for the third; r1 is the format options dictionary,
        // which nothing here reads; r2 is the format.
        id target = append ? (id)objectFor(cpu.r[0]) : nil;
        auto fmt_string = (NSString*)objectFor(cpu.r[2]);
        std::string fmt = fmt_string ? [fmt_string UTF8String] : "";
        const std::string built =
            sym == "_CFStringCreateWithFormatAndArguments"
                ? formatFromGuestVaList(fmt, cpu.r[3])
                : formatFromGuest(fmt, interpreter, 3);
        NSString* text = @(built.c_str());
        if (append) {
            // Only a mutable string can be appended to, and only one this side
            // can vouch for: a CFStringRef the guest built by some other route
            // is still an object, and asking an immutable one to append is a
            // raise CoreFoundation makes rather than an answer. The class test
            // does not tell the two apart -- every CFString answers YES to
            // NSMutableString -- so the append is caught as well, and an
            // immutable string is left as it was.
            if ([target isKindOfClass:NSMutableString.class]) {
                @try {
                    [(NSMutableString*)target appendString:text];
                } @catch (NSException*) {
                }
            }
            returnToGuest(interpreter, 0);
        } else {
            // The Create Rule: the caller owns the answer and CFReleases it.
            // Autoreleased, that release was one too many -- the table's
            // reference absorbed it -- and the guest's ledger could not be
            // told what it owned; see dispatch.
            returnToGuest(interpreter, handleFor((void*)[text copy]));
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 95

    // Plain C entry points whose signature is known statically. These do not
    // need the encoding-driven marshaller; writing them out is both clearer
    // and a place to put behaviour that differs from the native function.
    case 95: {
    if (sym == "_NSStringFromClass") {
        // Nil for nil, which is Foundation's answer and what a walk up the
        // superclass chain ends on: the New Relic agent names every class to
        // the root and one more, and the refusal ended the block.
        if (!cpu.r[0]) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        Class c = (Class)objectFor(cpu.r[0]);
        if (!c) c = (Class)classForGuestAddress(cpu.r[0]);
        if (!c) {
            r.error = "NSStringFromClass: argument is not a class";
            return r;
        }
        const std::string n = guestVisibleClassName(c);
        returnToGuest(interpreter, handleFor((void*)[NSString stringWithUTF8String:n.c_str()]));
        r.handled = true;
        return r;
    }
    }  // and on into case 96
    // No native selector is involved in either direction. A guest SEL is the
    // address of its own name in guest memory -- see guestSelector -- so the
    // name is already there to make a string out of, and a name to turn into a
    // selector only has to be put somewhere the guest can hold. Registering it
    // with the native runtime as well would hand back a host pointer, which is
    // not what the guest's own dispatch compares against.
    case 96: {
    if (sym == "_NSStringFromSelector") {
        NSString* name = nil;
        if (uint32_t p = cpu.r[0]) {
            uint32_t end = memory_.regionEnd(p);
            const char* s = reinterpret_cast<const char*>(memory_.host(p));
            if (end > p && strnlen(s, end - p) < end - p) {
                name = [NSString stringWithUTF8String:s];
            }
        }
        returnToGuest(interpreter, name ? handleFor((void*)name) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 97
    case 97: {
    if (sym == "_NSSelectorFromString") {
        uint32_t sel = 0;
        // Whatever the handle holds rather than whatever it was meant to, for
        // the reason NSClassFromString gives above.
        id name = (id)objectFor(cpu.r[0]);
        if ([name isKindOfClass:objc_getClass("NSString")]) {
            sel = guestSelector([(NSString*)name UTF8String]);
        }
        returnToGuest(interpreter, sel);
        r.handled = true;
        return r;
    }
    }  // and on into case 98
    // Whichever of the two launch callbacks the delegate has.
    //
    // UIKit picks one: an app that implements the options form is told about
    // launch through it and never hears the older message. Apps of this era
    // implement only `applicationDidFinishLaunching:`, and sending them
    // nothing is indistinguishable from an app that draws no first screen.
    case 98: {
    auto sendLaunchCallback = [&](id delegate) {
#if TARGET_OS_IPHONE
        // The guest's own application where it made one: a guest can cast the
        // argument to its subclass and send it a message of its own.
        UIApplication* app = guest_application_ ? (UIApplication*)guest_application_
                                                : [UIApplication sharedApplication];
#else
        id app = nil;
#endif
        // And before either, the one iOS 6 added: UIKit sends it once the main
        // interface is loaded and before state restoration, whichever of the
        // others the delegate has, and an app may build its whole interface
        // there. A guest with no main storyboard key can make the window in
        // its -application:willFinishLaunchingWithOptions:, read its
        // storyboard there and make it key -- and with nothing sending it,
        // its launch ended with no window at all. What it answers
        // only says whether a launch URL is still to be opened.
        //
        // The options are nil for an app that was started by its icon. See
        // handed_from_outside.mm for what else there may be, in an app that is
        // one to the system.
        NSDictionary* const options = [(NSDictionary*)launch_options_ autorelease];
        launch_options_ = nullptr;
        bool open_it = true;
        SEL will_finish =
            sel_registerName("application:willFinishLaunchingWithOptions:");
        if ([delegate respondsToSelector:will_finish]) {
            using LaunchFn = signed char (*)(id, SEL, id, id);
            LaunchFn fn = (LaunchFn)class_getMethodImplementation(
                object_getClass(delegate), will_finish);
            open_it = fn(delegate, will_finish, app, options);
        }
        SEL with_options =
            sel_registerName("application:didFinishLaunchingWithOptions:");
        SEL plain = sel_registerName("applicationDidFinishLaunching:");
        // And an application of the app's own hears of its launch where the
        // delegate has a method for neither: of iPhone OS 2 there are apps that
        // are a UIApplication and have a bare NSObject in the main nib for a
        // delegate. An iPhone of iOS 9 tells it so of the launch and of nothing
        // else (tools/devprobe, fw_application).
        if (id const own = (id)guest_application_;
            own && ![delegate respondsToSelector:with_options] && ![delegate respondsToSelector:plain] &&
            (guestImplements(own, sel_getName(with_options)) || guestImplements(own, sel_getName(plain)))) {
            NSLog(@"ios32: the delegate, %s, has no method for the launch; the application hears of it",
                  object_getClassName(delegate));
            delegate = own;
        }
        if ([delegate respondsToSelector:with_options]) {
            using LaunchFn = signed char (*)(id, SEL, id, id);
            LaunchFn fn = (LaunchFn)class_getMethodImplementation(
                object_getClass(delegate), with_options);
            launch_result_ = fn(delegate, with_options, app, options);
            open_it = open_it && launch_result_;
        } else {
            if ([delegate respondsToSelector:plain]) {
                using LaunchFn = void (*)(id, SEL, id);
                LaunchFn fn = (LaunchFn)class_getMethodImplementation(
                    object_getClass(delegate), plain);
                fn(delegate, plain, app);
                launch_result_ = 1;
            }
        }
        // And what UIKit posts once the delegate has been told, whichever
        // way it was told and whether or not it had a method for it:
        // UIApplicationDidFinishLaunchingNotification, the application its
        // object and the options its userInfo. It comes after the callback has returned
        // and before -applicationDidBecomeActive:, which the callers pay
        // next (payOwedBecomeActive).
        //
        // UIKit posted it once, for the launcher, before any guest was
        // loaded, so no guest ever heard it. Code that cannot have the
        // delegate's method waits for it instead: a category's +load that
        // subscribes and makes its objects in the handler, which is how the
        // plugins of a game engine can start. Such a handler can make the
        // object a splash screen later waits on, and with no notification
        // the sends that should have reached it went to nil, silently, and
        // the splash never ended.
        //
        // Through the default centre, as UIApplicationDidBecomeActive is
        // posted for a guest: whoever in the process observes it hears it
        // again at each guest launch. IOS32_LAUNCH_NOTIFICATION=0 leaves it
        // unposted.
        static const bool post_did_finish = [] {
            const char* v = getenv("IOS32_LAUNCH_NOTIFICATION");
            return !(v && v[0] == '0' && !v[1]);
        }();
        if (!post_did_finish || shut_down_ || died_) return;
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"UIApplicationDidFinishLaunchingNotification"
                          object:app
                        userInfo:options];
#if TARGET_OS_IPHONE
        // And the URL is opened as any other is, unless the delegate said it
        // had seen to that. So with an item of the icon's menu.
        if (NSURL* url = open_it ? options[UIApplicationLaunchOptionsURLKey] : nil)
            tellGuestToOpen((void*)url, (void*)options[UIApplicationLaunchOptionsSourceApplicationKey]);
        if (id item = open_it ? options[UIApplicationLaunchOptionsShortcutItemKey] : nil) tellGuestOfItem((void*)item);
#endif
    };

    // UIApplicationMain does not return on a device: the run loop it starts
    // is the rest of the process. Here the host has the run loop, so the
    // launch has to come back to it -- but not through the guest's main(),
    // whose remaining lines are the ones a device never runs. A guest built
    // on Chromium's base library holds a base::AtExitManager on main()'s
    // stack, and returning into main ran its destructor: every lazy instance
    // it had registered was destroyed and every one of their pthread keys
    // deleted, so its thread-locals read null on every thread from then on, and the first
    // use of one faulted.
    // The call is ended as if main had returned instead, and main's frame is
    // left where it is on the main stack -- below the callback slices, so
    // nothing reuses it. See ios32-exit0-after-uiapplicationmain.
    auto endLaunchCall = [&](Interpreter& in) {
        in.cpu().r[0] = 0;
        in.cpu().pc() = kReturnSentinel;
    };
    if (sym == "_UIApplicationMain") {
        setBeforeApplicationMain(false);
        // Everything after this runs in a slice, and the outermost one starts
        // directly under the frame this is called from: on a device the run
        // loop's callbacks are deeper frames of main()'s own stack. A runtime
        // that takes a local in main() as its stack base then scans down from
        // any callback's sp to it and finds only frames. See kGuestStackTop.
        // Only from the main stack, which is where main() is.
        if (cpu.sp() > kCallStackTop && cpu.sp() <= kGuestStackTop)
            setMainFrameFloor((cpu.sp() - 64) & ~0xFu);
        id name_obj = (id)objectFor(cpu.r[3]);
        std::string want = name_obj ? [(NSString*)name_obj UTF8String] : std::string();
        // The guest's bundle is made on first use, and everything below reads
        // it -- the main nib, the principal class, the delegate's Info.plist
        // keys. An app whose main() asks nothing of +mainBundle before this
        // reached here with none, and its nil delegate name skipped the main
        // nib altogether ("delegate class name is not an object").
        guestBundle();
#if TARGET_OS_IPHONE
        // No delegate class named. An app of that era declares one in its main
        // nib instead, and expects UIApplicationMain to load it -- so the nib
        // is where its delegate, its window and its first view controller all
        // come from, and nothing at all happens until it is read.
        // The main nib, read the way UIApplicationMain read it, and what it
        // says the delegate is. False with r.error set when the nib raised.
        auto loadMainNib = [&](id* nib_delegate) -> bool {
            *nib_delegate = nil;
            if (!guest_bundle_) return true;
            NSBundle* bundle = (NSBundle*)guest_bundle_;
            NSString* nib = guestInfoKey(bundle, @"NSMainNibFile");
            if (!nib.length) return true;
            // A main nib the bundle does not have. iPhone OS 2 and 3 went on
            // without it -- a missing nib was a nil, not a raise -- and an app
            // whose Info.plist kept the template's MainWindow after its own
            // window came to be made in code launched from the delegate class
            // it handed UIApplicationMain. UIKit raises here now, and such a
            // guest never started. The same lookup UIKit makes.
            if (![bundle pathForResource:nib ofType:@"nib"] &&
                ![bundle pathForResource:nib ofType:nil]) {
                NSLog(@"ios32: UIApplicationMain: the main nib %@ is not in the bundle; "
                      @"going on without it, as iPhone OS 3 did", nib);
                return true;
            }
            {
                Ios32NibOwner* owner = [[[Ios32NibOwner alloc] init] autorelease];
                [mainNibOwners() addObject:owner];  // see mainNibOwners
                owner.application = (id)guest_application_;
                // The delegate is the app's as soon as the nib connects it,
                // not once the whole nib has been read: a guest's view
                // controller can build its framebuffer from -awakeFromNib, and
                // its first complete framebuffer record the screen size off
                // [[[UIApplication sharedApplication] delegate] viewController]
                // -- which was nil, so the screen was 0x0 for the rest of the
                // run and a loop fitting text to it never ended.
                //
                // And whether or not the application has a delegate already:
                // one made from the class UIApplicationMain was handed, or
                // one an application subclass set in its -init. The outlet is
                // the application's own `delegate`, so connecting it is a
                // -setDelegate: that replaces whichever was there, and it is
                // made, like every connection, before the first
                // -awakeFromNib. Left until the nib had been read, a game
                // whose main() names one class and whose nib connects an
                // instance of another had its view controller's -awakeFromNib
                // keep the named one -- which has none of the methods the
                // controller then sends its delegate every frame. The one
                // replaced is not released: nothing of this side's points at
                // it any more, and on a device it stayed alive the same way.
                owner.connected = ^(id connected) {
                    if (connected && connected != (id)launched_delegate_)
                        launched_delegate_ = (void*)[connected retain];
                };
                NSArray* top = nil;
                // What the main nib makes is the guest's; see GuestMakes.
                std::optional<GuestMakes> making(std::in_place);
                @try {
                    top = [bundle loadNibNamed:nib owner:owner options:nil];
                } @catch (id ex) {
                    // What was thrown need not be an exception: an exception
                    // through the rule, and anything else written only where
                    // it is a framework's object -- a thrown string keeps its
                    // text. See framework_object.h.
                    auto raisedForTheLog = [](id thrown) -> std::string {
                        if (ios32::objectOfKind(thrown, [NSException class]))
                            return ios32::exceptionForTheLogUTF8(thrown);
                        @autoreleasepool {
                            id told = ios32::forTheLog(thrown, NSObject.class);
                            return ios32::utf8ForTheLog(ios32::objectOfKind(told, [NSString class])
                                                            ? told
                                                            : [told description]);
                        }
                    };
                    owner.connected = nil;
                    r.error = std::string("UIApplicationMain: loading ") +
                              nib.UTF8String + " raised " + raisedForTheLog(ex);
                    return false;
                }
                making.reset();
                owner.connected = nil;
                id from_nib = owner.delegate;
                *nib_delegate = from_nib;
                {
                    NSMutableArray* names = [NSMutableArray array];
                    for (id obj in top) [names addObject:@(object_getClassName(obj))];
                    NSLog(@"ios32: main nib %@: %lu top-level object(s) %@; its delegate is %s",
                          nib, (unsigned long)top.count, [names componentsJoinedByString:@" "],
                          from_nib ? object_getClassName(from_nib) : "none");
                    // UIKit reads a nib with errors set rather than raised,
                    // and gives up on all of it when one object will not
                    // decode: nothing is raised and nothing comes back.
                    if (!top.count && !from_nib) {
                        NSLog(@"ios32: the nib decoded nothing: %@ gave no object and no "
                              @"delegate, as when one object in it cannot be unarchived", nib);
                    }
                }
                // The main nib's top-level objects are the application's for
                // as long as it runs, as UIKit kept them. An object of the
                // guest's that nothing else points at -- a table's data source
                // and delegate, which a table holds without retaining -- lives
                // in the nib alone. Left to the autoreleased array, it went at
                // the first drain: a guest's table view controller did,
                // and when its list was shown UIKit walked to the recycled
                // block and raised "missing its initial trait collection".
                // A host object is held as one the guest took a reference of,
                // which is what the session's teardown gives back.
                for (id obj in top) {
                    [obj retain];
                    if (!isSynthesisedClass((const void*)object_getClass(obj)) &&
                        ledgered(handleFor((void*)obj)))
                        guestTookReference((const void*)obj);
                }
                // The delegate is the app's from here, before any window is
                // shown: showing the main window loads its root controller's
                // view, and a -viewDidLoad that asks
                // [[UIApplication sharedApplication] delegate] for its own app
                // delegate -- a main menu's can -- got
                // the launcher's, because this was only recorded after the
                // windows were up.
                if (from_nib && !launched_delegate_) launched_delegate_ = (void*)[from_nib retain];
                // The window in the main nib is the app's entire screen, and an
                // app built this way shows it nowhere: it was archived hidden
                // under a flag saying visible-at-launch, and honouring that
                // flag was the nib loader's half of the bargain back when a nib
                // and an application were the same thing. Read as an ordinary
                // bundle resource the objects all arrive and the flag does not,
                // so the guest's whole interface is left with nothing holding
                // it -- no scene, still hidden, never laid out, and for a view
                // that builds its framebuffer in -layoutSubviews that is a
                // layer which never has a drawable to draw into.
                // And before any of it is shown: a landscape app of before iOS 8
                // whose nib is a window and a GL view, with no controller UIKit
                // turned, turned its own world, so it has the upright screen and
                // its window is the launcher's to turn. See
                // mainNibIsAWindowNobodyTurned.
                if (g_screen_follows_orientation && g_screen_bounds_upright &&
                    mainNibIsAWindowNobodyTurned(top)) {
                    guestTurnsItselfAfterAll();
                    NSLog(@"ios32: the main nib is a window and a GL view with no "
                          @"view controller UIKit turned (none, or plain ones "
                          @"before iOS 6), in a binary from before iOS 8, so the "
                          @"app turns its own world; it gets the upright screen and "
                          @"its window is turned");
                }
                for (id obj in top) {
                    if (![obj isKindOfClass:UIWindow.class]) continue;
                    adoptWindow((void*)obj);
                    [(UIWindow*)obj makeKeyAndVisible];
                }
            }
            return true;
        };
        // The principal class, where the guest named one of its own -- see
        // makeGuestApplication -- made before anything else, as UIKit made
        // it. Both paths below need it: an application subclass may make its
        // own delegate in its -init, and then names no delegate class at all.
        auto makePrincipal = [&]() -> id {
            id principal_obj = (id)objectFor(cpu.r[2]);
            // None named, which is how most apps call it: UIKit then took
            // the class from the Info.plist's NSPrincipalClass. A guest can name
            // its application subclass there and nowhere else, and its view
            // controllers send it a message the launcher's own application has
            // never heard of.
            if (!principal_obj && guest_bundle_)
                principal_obj = guestInfoKey((NSBundle*)guest_bundle_, @"NSPrincipalClass");
            if (!principal_obj) return nil;
            const std::string principal = [(NSString*)principal_obj UTF8String] ?: "";
            Class pcls = principal.empty() ? nil : (Class)classForGuestName(principal);
            if (!pcls && !principal.empty()) pcls = objc_getClass(("ios32_" + principal).c_str());
            if (!pcls || pcls == [UIApplication class] ||
                !classDescendsFrom((const void*)pcls, [UIApplication class]))
                return nil;
            return (id)makeGuestApplication((void*)pcls);
        };
        id from_nib = nil;
        if (want.empty() && guest_bundle_) {
            // A guest's application subclass can make its delegate in -init and
            // set it, with main() naming the application class and no
            // delegate: the delegate is whatever the application has once it
            // is made.
            id app_delegate = nil;
            id principal = embedded_ ? makePrincipal() : nil;
            if (principal) {
                // Whatever its -init set, which the setDelegate: arm in
                // msgSendBody kept as the guest's own.
                app_delegate = (id)launched_delegate_;
            }
            if (!loadMainNib(&from_nib)) return r;
            if (!from_nib) from_nib = app_delegate;
            // And an application that is its own delegate: the shape of
            // iPhone OS 2, where the subclass of UIApplication implemented
            // -applicationDidFinishLaunching: itself and UIKit sent it there.
            // Such an app can name its AppDelegate -- a UIApplication -- as
            // the principal class, no delegate class, and a main nib holding
            // nothing but File's Owner.
            if (!from_nib && principal &&
                (guestImp((void*)principal, "applicationDidFinishLaunching:") ||
                 guestImp((void*)principal, "application:didFinishLaunchingWithOptions:"))) {
                NSLog(@"ios32: UIApplicationMain: the application %s is its own delegate",
                      object_getClassName(principal));
                from_nib = principal;
            }
            if (!from_nib) {
                r.error = "UIApplicationMain: no delegate class and no main nib "
                          "delegate";
                return r;
            }
            if (!launched_delegate_) launched_delegate_ = (void*)[from_nib retain];
            launched_ = true;
            observeAppLifecycle();
            sendLaunchCallback(from_nib);
            payOwedBecomeActive();
            endLaunchCall(interpreter);
            r.handled = true;
            return r;
        }
#endif
        if (!name_obj) {
            r.error = "UIApplicationMain: delegate class name is not an object";
            return r;
        }
        // This session's registration first: a relaunch registers under
        // numbered names, so a global lookup by the guest's own name would
        // hand back the previous session's delegate class.
        Class cls = (Class)classForGuestName(want);
        // Under this app's own prefix, which is where a class the guest made
        // at run time with objc_allocateClassPair is registered: MonoTouch
        // makes its AppDelegate that way and names it to UIApplicationMain.
        if (!cls) cls = objc_getClass((classPrefix() + want).c_str());
        if (!cls) cls = objc_getClass(want.c_str());
        if (!cls) cls = objc_getClass(("ios32_" + want).c_str());
        if (!cls) {
            size_t near = 0;
            for (const auto& [k, v] : classes_by_guest_name_)
                if (k.find(want) != std::string::npos && near++ < 4)
                    NSLog(@"ios32: UIApplicationMain: a guest class named %s is %s",
                          k.c_str(), class_getName((Class)v));
            r.error = "UIApplicationMain: no class named " + want;
            return r;
        }
#if TARGET_OS_IPHONE
        if (embedded_) {
            // The host already owns UIApplication and the run loop, so the
            // only parts of UIApplicationMain the guest actually needs are
            // its delegate existing and being told the app launched. Its
            // window, display link and touch handling all attach themselves
            // to the running loop from there, exactly as they would have.
            // The principal class, where the guest named one of its own --
            // see makeGuestApplication. Made before the delegate, as UIKit
            // made it, so the delegate's own -init already finds it.
            makePrincipal();
            // And a delegate that is the application itself, which has to be
            // the same instance and cannot be another UIApplication.
            id delegate = nil;
            if (cls != [UIApplication class] &&
                classDescendsFrom((const void*)cls, [UIApplication class])) {
                id app = (id)guest_application_;
                if (!app || !classDescendsFrom(nativeClassOf(app), cls))
                    app = (id)makeGuestApplication((void*)cls);
                delegate = [app retain];
            } else {
                delegate = [[cls alloc] init];
            }
            if (!delegate) {
                r.error = "UIApplicationMain: could not instantiate " + want;
                return r;
            }
            launched_delegate_ = (void*)delegate;
            // And the main nib, which UIApplicationMain reads whether or not a
            // delegate class was named. An app of the iOS 4 template names
            // its delegate *and* keeps MainWindow.nib, whose File's Owner
            // outlet makes the nib's own instance of that class the delegate
            // and whose window is that delegate's `window`: unread, such a
            // guest's launch sent -setRootViewController: and -makeKeyAndVisible to
            // a window nothing had loaded, and nothing was ever on screen.
            // The nib's delegate is connected last, so it is the one the app
            // has; the named instance stays alive, as it did on a device,
            // with nothing pointing at it.
            // A nib that will not load is said and passed over: the named
            // delegate is what this path launched before it read the nib, and
            // it still can.
            {
                id nib_delegate = nil;
                if (!loadMainNib(&nib_delegate)) {
                    NSLog(@"ios32: %s; launching the named delegate without it",
                          r.error.c_str());
                    r.error.clear();
                    // Whatever the nib connected before it raised is not
                    // what is launched.
                    launched_delegate_ = (void*)delegate;
                }
                // Made the app's, and held for it, by the connection itself
                // -- see owner.connected -- so there is nothing to take here
                // but the name the launch is sent to. Held here only where
                // something set another meanwhile.
                if (nib_delegate && nib_delegate != delegate) {
                    delegate = nib_delegate;
                    if ((id)launched_delegate_ != delegate)
                        launched_delegate_ = (void*)[delegate retain];
                }
            }
            launched_ = true;
            observeAppLifecycle();
            // The main storyboard, which is UIApplicationMain's other half on
            // an app of this shape: the delegate class is named in code and
            // the interface is not built anywhere in it. On a device UIKit
            // reads UIMainStoryboardFile, makes the window, seats the initial
            // controller, hands the window to the delegate's `window`
            // property, and only then says the app finished launching -- so
            // the delegate's own launch code is entitled to a window that
            // already exists. Such an app's launch ran to
            // the end and put nothing on screen, because nothing here had
            // read the storyboard it left its entire interface in.
            //
            // The window is made the size the guest is told its screen is,
            // not the size the screen happens to be -- the same 320x480-era
            // rectangle every other answer in this bridge is scaled to.
            UIWindow* sb_window = nil;
            if (guest_bundle_) {
                NSBundle* bundle = (NSBundle*)guest_bundle_;
                NSString* sb_name =
                    guestInfoKey(bundle, @"UIMainStoryboardFile");
                if ([sb_name isKindOfClass:[NSString class]] && sb_name.length) {
                    @try {
                        UIViewController* root = nil;
                        {
                            // What the storyboard makes is the guest's; see
                            // GuestMakes.
                            const GuestMakes making;
                            UIStoryboard* sb =
                                [UIStoryboard storyboardWithName:sb_name
                                                          bundle:bundle];
                            root = [sb instantiateInitialViewController];
                        }
                        if (root) {
                            unsigned sw = 320, sh = 480;
                            if (const char* spec = screenOverride()) {
                                sscanf(spec, "%ux%u", &sw, &sh);
                            }
                            sb_window = [[UIWindow alloc]
                                initWithFrame:CGRectMake(0, 0, sw, sh)];
                            sb_window.rootViewController = root;
                            adoptWindow((void*)sb_window);
                            if ([delegate respondsToSelector:sel_registerName(
                                              "setWindow:")]) {
                                ((void (*)(id, SEL, id))objc_msgSend)(
                                    delegate, sel_registerName("setWindow:"),
                                    sb_window);
                            }
                        } else {
                            NSLog(@"ios32: storyboard %@ has no initial "
                                  @"view controller",
                                  sb_name);
                        }
                    } @catch (NSException* ex) {
                        // Loudly, and without ending the launch: a delegate
                        // that builds a window of its own still can, and a
                        // blank screen with this line above it says what to
                        // fix.
                        NSLog(@"ios32: main storyboard %@ raised %@", sb_name,
                              ios32::exceptionNameAndReasonForTheLog(ex));
                    }
                }
            }
            sendLaunchCallback(delegate);
            // After the callback, the way UIKit orders it: the delegate's
            // launch code runs against a window that exists but is not yet
            // key, and whatever it swapped or configured is what becomes
            // visible.
            if (sb_window) [sb_window makeKeyAndVisible];
            payOwedBecomeActive();
            endLaunchCall(interpreter);
            r.handled = true;
            return r;
        }
        // Hand the process to UIKit under the guest's delegate class. This does
        // not return: from here on the run loop drives everything and every
        // callback re-enters guest code through an IMP trampoline.
        launched_ = true;
        NSString* cls_name = [NSString stringWithUTF8String:class_getName(cls)];
        int argc = 1;
        char program[] = "ios32";
        char* argv[] = {program, nullptr};
        launch_result_ = UIApplicationMain(argc, argv, nil, cls_name);
        returnToGuest(interpreter, launch_result_);
        r.handled = true;
        return r;
#else
        // No UIKit on this host, so stand in for the part that matters:
        // instantiate the delegate and send it the launch callback. That is
        // the first native -> guest call, and the whole reason the IMP
        // trampolines exist.
        id delegate = [[cls alloc] init];
        if (!delegate) {
            r.error = "UIApplicationMain: could not instantiate " + want;
            return r;
        }
        launched_delegate_ = (void*)delegate;
        launched_ = true;
        sendLaunchCallback(delegate);
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
#endif
    }
    }  // and on into case 99
    // The three ways a guest asks where it may write, all answered with the
    // host's container and all rewritten to this guest's corner of it. See
    // setGuestContainer.
    case 99: {
    if (sym == "_NSSearchPathForDirectoriesInDomains") {
        NSArray* paths = NSSearchPathForDirectoriesInDomains(
            static_cast<NSSearchPathDirectory>(cpu.r[0]),
            static_cast<NSSearchPathDomainMask>(cpu.r[1]), cpu.r[2] != 0);
        NSMutableArray* mine = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString* p in paths) [mine addObject:guestContainerPath(p)];
        returnToGuest(interpreter, handleFor((void*)[[mine copy] autorelease]));
        r.handled = true;
        return r;
    }
    }  // and on into case 100
    case 100: {
    if (sym == "_NSTemporaryDirectory") {
        returnToGuest(interpreter, handleFor((void*)guestContainerPath(NSTemporaryDirectory())));
        r.handled = true;
        return r;
    }
    }  // and on into case 101
    case 101: {
    if (sym == "_NSHomeDirectory") {
        returnToGuest(interpreter, handleFor((void*)guestContainerPath(NSHomeDirectory())));
        r.handled = true;
        return r;
    }
    }  // and on into case 102
    // CFUUID's sixteen bytes, which cross by value in both directions.
    //
    // Here rather than beside the other CoreFoundation shims in cg_bridge.mm:
    // that file's CoreFoundation half is inside `#if TARGET_OS_IPHONE`,
    // because most of what it answers is CoreGraphics and UIKit -- so a bridge
    // put there cannot be reached from the macOS harness at all, and these two
    // are exactly the kind that has to be, being where a silent wrong answer
    // would live. CFUUID is on both systems.
    //
    // The generator refuses both -- "CFUUIDBytes: not a run of whole words
    // this can read" -- and it is right to: a CFUUIDBytes is sixteen UInt8
    // fields, so it is neither a pointer nor a run of guest words, and the two
    // directions do not even use the same rule. Eight of the twenty-six staged
    // apps ask for the bytes and four build a UUID back out of them; it is how
    // an app of this era makes a device identifier now that -uniqueIdentifier
    // is gone.
    //
    // Both rules were read off real call sites rather than assumed:
    //
    //   * The *return* is indirect. One compiled caller is
    //     `sub sp, #0x14 / mov r6, sp / ... / mov r0, r6 / mov r1, r5 / bl
    //     _CFUUIDGetUUIDBytes / mov r0, r4 / mov r1, r6 / mov r2, #0x10 / bl
    //     _memcpy` -- r0 is a sixteen-byte slot the caller owns, the CFUUIDRef
    //     has shifted along into r1, and what the caller reads afterwards is
    //     the slot. AAPCS returns any composite wider than a word this way.
    //     Another caller settles it outright: its next instruction after
    //     the call is `ldm sp, {r0, r1, r2, r3}`, which reloads the sixteen
    //     bytes from the buffer and would be throwing the answer away if the
    //     answer had come back in those four registers.
    //
    //   * The *argument* is not. A third caller reads the
    //     bytes field by field out of a CFUUIDBytes it already has --
    //     `ldr r2, [r0, #4] / ldr r3, [r0, #8] / ldr r1, [r0] /
    //     ldr r0, [r0, #0xc] / str r0, [sp] / mov r0, r4 / blx` -- so struct
    //     offsets 0, 4 and 8 go in r1, r2 and r3, offset 12 goes in the first
    //     stack word, and the allocator is in r0. A composite passed by value
    //     goes in the core registers and spills the remainder; only the return
    //     is ever handed over by address.
    //
    //     Note where it starts: r1, an odd register, with nothing skipped.
    //     CFUUIDBytes is sixteen UInt8 fields, so its alignment is one and the
    //     even-register rule that would apply to an eight-byte-aligned
    //     composite does not. `sub sp, #4` at the head of that frame is the
    //     rest of the proof -- exactly one word of outgoing argument area.
    //
    // Getting either backwards would be silent. A reader that took r0 as the
    // CFUUIDRef would ask a stack address what its bytes were, and a writer
    // that passed the sixteen bytes by pointer would build a UUID out of the
    // address rather than out of the value -- and both answer a plausible
    // sixteen bytes that are simply not the guest's UUID.
    case 102: {
    if (sym == "_CFUUIDGetUUIDBytes") {
        const uint32_t out = cpu.r[0];
        auto* uuid = (CFUUIDRef)objectFor(cpu.r[1]);
        // Zeros for a UUID this side does not have, which is what the real one
        // answers for a null CFUUIDRef -- and the slot is written whatever
        // happens, because the caller reads it on the next instruction and it
        // holds whatever its frame last spilled there.
        CFUUIDBytes bytes = {};
        // An NSUUID is not a CFUUID -- the two were never toll-free bridged --
        // but -[UIDevice identifierForVendor] answers one, and apps of the day
        // handed it straight to CFUUIDGetUUIDBytes. The CoreFoundation of the
        // time read the bytes without asking what it had been given; today's
        // asserts on the type and takes the launcher with it. The NSUUID's own
        // bytes are what such a caller meant.
        if (uuid && CFGetTypeID((CFTypeRef)uuid) == CFUUIDGetTypeID()) {
            bytes = CFUUIDGetUUIDBytes(uuid);
        } else if (uuid && [(id)uuid isKindOfClass:[NSUUID class]]) {
            [(NSUUID*)uuid getUUIDBytes:reinterpret_cast<unsigned char*>(&bytes)];
        }
        // The span is checked before it is touched, as every write into guest
        // memory here is: bridge code runs with the guest fault handler
        // disarmed, so dropping a write is survivable in a way faulting is not.
        if (out && memory_.regionEnd(out) >= static_cast<uint64_t>(out) + sizeof bytes) {
            memory_.writeBytes(out, &bytes, sizeof bytes);
        }
        // An indirect return answers with the same address it was given. No
        // caller in the corpus reads it -- one clobbers r0 on the next
        // instruction and another overwrites it -- so nothing there would
        // catch its absence, which is the reason to be sure it is here.
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    }  // and on into case 103
