// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 1 of 9: from its first statement to the special cases.
    BridgeResult result;
    CpuState& cpu = interpreter.cpu();

    // objc_msgSend_stret puts the caller's return buffer in r0, so the
    // receiver and selector shift along one register.
    const uint32_t recv_reg = stret ? 1 : 0;
    const uint32_t sel_reg = stret ? 2 : 1;
    uint32_t recv_handle = cpu.r[recv_reg];
    Class start_class = nil;  // where method lookup begins, for super sends
    // Whether the method making the super send is one the guest's own image
    // declares, as opposed to a guest category on a class the host owns. The
    // allocWithZone: case below turns on it: which heap the instance belongs
    // on is the sender's question, not the selector's.
    bool from_guest_class = false;

    if (super) {
        // Both super sends take a pointer to `struct objc_super` -- two guest
        // words holding the receiver and a class. Which class is the whole
        // difference between them: super2's is the calling method's own, and
        // lookup starts at its superclass; super's is already the one to start
        // at. See below.
        uint32_t sup = recv_handle;
        recv_handle = memory_.read<uint32_t>(sup);
        uint32_t cls_field = memory_.read<uint32_t>(sup + 4);
        // Resolved as a class and only as a class. A guest class_t address is
        // mapped memory, so asking objectFor would answer with the guest's own
        // bytes read as an object -- and the first question the runtime is
        // asked about that is a fault inside libobjc rather than anything this
        // side can report. It took the host down on the first class-method
        // super send any of these apps made.
        Class defining = isHandle(cls_field) ? (Class)objectFor(cls_field)
                                             : (Class)classForGuestAddress(cls_field);
        // A class_t the image holds itself rather than a handle the class
        // binding wrote: the sender is a guest class, and its instances are
        // the guest window's.
        from_guest_class = !isHandle(cls_field);
        if (!defining) {
            // With the word itself, which is the whole of what can be said
            // about why: a handle that names nothing, a class_t address this
            // side never registered, or neither.
            char word[64];
            snprintf(word, sizeof word, " (its class word %#x is %s)", cls_field,
                     isHandle(cls_field) ? "a handle naming nothing"
                     : memory_.isMapped(cls_field) ? "guest memory, not a class"
                                                : "unmapped");
            result.error = std::string(super2
                               ? "objc_msgSendSuper2: cannot resolve the defining class"
                               : "objc_msgSendSuper: cannot resolve the class to start at") +
                           word;
            return result;
        }
        // objc_msgSendSuper is the older of the two and the field means
        // something else in it: the struct already holds the class to start
        // at, so taking its superclass would skip a whole class's methods.
        // Compilers of this era emitted both -- super2 came in with the
        // non-fragile ABI so that a superclass could change between builds --
        // and a static library linked into a guest may still import the
        // first. Nothing answered it, and an unanswered import is a guest
        // that stops.
        if (!super2) {
            start_class = defining;
        } else {
            start_class = class_getSuperclass(defining);
            if (!start_class) {
                result.error = "objc_msgSendSuper2: no superclass";
                return result;
            }
        }
    }

    // A class the guest read out of an instance: [isa alloc], [obj->isa name].
    // The method's self is then the class by the word every other place has for it.
    if ((recv_handle & 1u) && !super) {
        if (void* named = classAnIsaWordNames(recv_handle)) {
            recv_handle = handleFor(named);
            cpu.r[recv_reg] = recv_handle;
        }
    }
    id receiver = (id)objectFor(recv_handle);
    if (!receiver && recv_handle) {
        // A class_t living in the image itself: the guest holds the raw
        // address of its own class, not a handle.
        receiver = (id)classForGuestAddress(recv_handle);
    }
    SEL sel = (SEL)cs.sel;
    const char* sel_name = cs.name;
    // Put back on the way out, whichever way that is, so that the handler
    // never names a send that has finished and a nested one leaves its
    // caller's in place.
    struct SendCrumb {
        const char* sel;
        uint32_t word;
        const void* obj;
        ~SendCrumb() {
            g_send_selector = sel;
            g_send_word = word;
            g_send_object = obj;
        }
    } send_crumb{g_send_selector, g_send_word, g_send_object};
    g_send_selector = sel_name;
    g_send_word = recv_handle;
    g_send_object = (const void*)receiver;

    // [[NSCharacterSet alloc] init] made a set the era could still add to:
    // CoreFoundation's character sets were mutable underneath, and nothing
    // checked. A guest's JSON writer can build its escape set exactly so -- alloc
    // and init of NSCharacterSet, then addCharactersInRange: and
    // addCharactersInString: -- and today's Swift Foundation traps on the
    // first of those, taking the launcher with it. NSCharacterSet itself, and
    // only itself, is allocated as NSMutableCharacterSet, which is the class
    // that answers both; what the guest asks of it as a character set is the
    // same either way.
    // A controller whose first message is not an initialiser is given one
    // first; see noteFreshController.
    if (receiver && g_fresh_count.load(std::memory_order_relaxed) &&
        !(cs.flags & CachedSel::kInitFamily)) {
        bool fresh = false;
        {
            std::lock_guard<std::mutex> lock(g_fresh_mu);
            if (g_fresh_controllers.erase((const void*)receiver)) {
                g_fresh_count.fetch_sub(1, std::memory_order_relaxed);
                fresh = true;
            }
        }
        if (fresh) {
            static int said = 0;
            if (said++ < 3) {
                NSLog(@"ios32: a %s was sent -%s before UIKit's initialiser had run; "
                      @"sent -init first",
                      object_getClassName(receiver), sel_name);
            }
            ((id(*)(id, SEL))objc_msgSend)(receiver, @selector(init));
        }
    }

    if (receiver && !super && (cs.flags & CachedSel::kAllocCall)) {
        static Class const charset = objc_getClass("NSCharacterSet");
        static Class const mutable_charset = objc_getClass("NSMutableCharacterSet");
        if ((Class)receiver == charset && mutable_charset) receiver = (id)mutable_charset;
    }

    // A guest block sent -copy, before it is treated as an object -- and
    // before the class check below, which is what "before" has to mean.
    //
    // A stack literal's address is the frame's, and a frame is reused: the
    // same four bytes were an object's handle a moment ago, so the tables
    // answer for it and answer with whatever that object has become -- two
    // guest words resolving to one host pointer, and that pointer already
    // freed. Refused as a receiver with no class this side can vouch for rather
    // than copied here, the send repeats for as long as the guest runs and ends
    // in a fault in objc_msgSend on the pointer nobody had stopped handing out.
    // Asking whether a value is a block before asking whether it is an object
    // is the rule this was on the wrong side of.
    //
    // The receiver of `[block copy]` is a stack literal, and messageable()
    // says yes to it because its first word is a cell this side bound -- so
    // the host's own -copy runs on guest bytes, hands the same pointer back,
    // and handleFor maps it to the guest address it came from. The literal is
    // then stored exactly as it arrived, the frame is reused, and the block's
    // invoke word becomes somebody else's local. See
    // [[ios32-block-before-object]]: the same wrong answer was already found
    // once, in objc_setProperty*_copy, and this is the plain message form of
    // it that nothing covered.
    //
    // cocos2d's -[CCMenuItem setBlock:] is one line, `block_ = [block copy]`,
    // and -activate calls block_(self): the first tap on a menu item branches
    // to four bytes of a dead frame and ends the touch delivery every time.
    //
    // Through blockCopyForGuest, so a literal is moved exactly once however
    // many people ask for it; see [[ios32-block-copy-helper-moves]], where the
    // guest's own copy helper is a move and a second copy finds nils.
    //
    // Here, ahead of the first messageable() rather than after the receiver
    // has been vouched for: a literal's isa is the __NSConcreteStackBlock cell
    // this side bound, and where that cell is depends on the image. Where it is
    // a guest-heap word, messageable() says no to it, and the Facebook SDK's
    // `_handler = [handler copy]` in -[FBRequestMetadata
    // initWithRequest:completionHandler:...] is refused as "guest bytes" --
    // ending -application:didFinishLaunchingWithOptions: before the delegate
    // has built anything.
    if (!super && !stret && recv_handle && (cs.flags & CachedSel::kSpecialCase) &&
        (!strcmp(sel_name, "copy") || !strcmp(sel_name, "copyWithZone:"))) {
        uint32_t copy = recv_handle;
        // Whether the answer is a copy made earlier, and what the literal
        // captured, for the line below: a guest block that runs with another
        // call's captures shows here as the same copy handed back for
        // literals whose captures differ. See blockCopyForGuest.
        const auto before = block_copies_.find(recv_handle);
        const uint32_t was = before != block_copies_.end() ? before->second.copy : 0;
        const uint32_t size = stackBlockSize(recv_handle);
        if (size && blockCopyForGuest(recv_handle, &copy)) {
            static uint32_t copied = 0;
            if (++copied <= 20) {
                char captured[96] = "";
                size_t at = 0;
                for (uint32_t off = kGuestBlockHeader; off + 4 <= size && off < kGuestBlockHeader + 24 &&
                                                       at + 12 < sizeof captured;
                     off += 4)
                    at += snprintf(captured + at, sizeof captured - at, " %#x",
                                   memory_.read<uint32_t>(recv_handle + off));
                NSLog(@"ios32: -%s of a guest block literal %#x -> %#x%s "
                      @"(invoke %#x, captures%s); from %#x", sel_name, recv_handle, copy,
                      copy == was ? " again" : "", memory_.read<uint32_t>(copy + 12),
                      at ? captured : " nothing", cpu.lr() & ~1u);
            }
            ++messages_;
            returnToGuest(interpreter, copy);
            result.handled = true;
            return result;
        }
    }

    // The receiver's class as nativeClassOf reads it, read once a send.
    //
    // For an object on the host's heap that read is a trap into the kernel --
    // the only read that cannot fault -- and a send asked for it again at
    // every place that wanted the class: for the census below, for the class
    // the send is looked up on, and once more for each special case that
    // tests what the receiver is. Two of those are on every send, and they
    // were most of what a send to a framework's object cost.
    //
    // Kept only where the read is that trap. A receiver inside the guest's
    // window is read with a memcpy every time, as it was: those are the
    // objects whose first word this side rewrites under a send -- a guest's
    // -dealloc leaves a corpse, an instance made by hand is constructed in
    // place -- and asking again there costs nothing. Kept for the pointer it
    // was read from, so a receiver that is replaced on the way down (a
    // protocol, a block, the guest's application, a presenter) is read anew.
    // And forgotten by every special case that sends the receiver something,
    // or hands it to something that may, and can still fall through to the
    // send: what a framework does to an object it is messaged through -- an
    // observer registered, a class swapped under it -- is not this side's to
    // know. A class that could not be read is not kept either, so a failure
    // is always a fresh one.
    //
    // And no class at all for a receiver whose isa is a guest's store that
    // names none it may have: see stored_isa below.
    const void* stored_isa = nullptr;
    struct {
        const void* of = nullptr;
        const void* cls = nullptr;
    } receiver_isa;
    auto receiverNativeClass = [&]() -> const void* {
        const void* r = (const void*)receiver;
        const uint8_t* p = static_cast<const uint8_t*>(r);
        if (p >= memory_.base() && p < memory_.base() + GuestMemory::kAddressSpace) {
            return r == stored_isa ? nullptr : nativeClassOf(r);
        }
        if (!receiver_isa.cls || receiver_isa.of != r) {
            receiver_isa.cls = nativeClassOf(r);
            receiver_isa.of = r;
        }
        return receiver_isa.cls;
    };
    auto forgetReceiverClass = [&] { receiver_isa.cls = nullptr; };
    // Whether what receiverNativeClass answers is the class it kept, read
    // some way back up the send, rather than one it has this moment read.
    auto receiverClassWasKept = [&] {
        return receiver_isa.cls && receiver_isa.of == (const void*)receiver;
    };

    // The class the guest's store into its instance's isa names, where the
    // instance may become it, and nil where it may not: one of the guest's
    // classes -- the address of a class_t of its image, or the handle of a
    // class it made at run time -- that is no metaclass and no Swift
    // metadata, and whose instances fit the block. A guest whose store
    // reached a longer class got a short object on the device too, but its
    // ivars were four bytes each there. `at` is the instance's guest address.
    auto classTheGuestStored = [&](uint32_t word, uint32_t at) -> Class {
        Class cls = nil;
        auto gc = guest_classes_.find(word);
        if (gc != guest_classes_.end()) {
            cls = (Class)gc->second;
        } else if (isHandle(word)) {
            // A class the guest made at run time is a handle to it.
            void* named = objectFor(word);
            if (named && isSynthesisedClass(named)) cls = (Class)named;
        }
        const uint32_t room = allocGuestBlockSize(at);
        return cls && !class_isMetaClass(cls) && !swiftMetadataFor((const void*)cls) && room &&
                       class_getInstanceSize(cls) <= room
                   ? cls
                   : nil;
    };
    // The instance at `at` made an instance of `cls`, as the store meant: see
    // the arm further down for which bits of the word are kept. Answers the
    // isa it has now.
    auto reclassAsTheGuestStored = [&](uint32_t at, Class cls) -> uint64_t {
        void* obj = memory_.host(at);
        uint64_t isa = 0;
        memcpy(&isa, obj, sizeof isa);
        const uint64_t mask = isaClassMask();
        const uint64_t kept = isa & ~mask & 0xffffffff00000000ull;
        const uint64_t named = (uint64_t)(uintptr_t)cls & mask;
        isa = kept ? (kept | named | 1u) : (uint64_t)(uintptr_t)cls;
        memcpy(obj, &isa, sizeof isa);
        object_setClass((id)obj, cls);
        static std::set<std::string> said;
        if (said.size() < 16 && said.insert(class_getName(cls)).second) {
            NSLog(@"ios32: the guest wrote %s into the isa of its instance at %#x "
                  @"itself; it is an instance of that class now",
                  class_getName(cls), at);
        }
        memcpy(&isa, obj, sizeof isa);
        return isa;
    };

    // An isa the guest wrote itself, told by the shape the store leaves, and
    // before anything reads a class out of the word.
    //
    // The store (`self->isa = X`; see the arm further down for who makes it
    // and what it meant) replaces the low half of the host's eight-byte isa
    // with the guest's word and leaves the high half: the count, and the top
    // of the class the instance had. That names no class, and read as one
    // word it is a host address nobody chose. The arm used to see the store
    // only once messageable() had said no -- and the census just below had
    // read the receiver's class out of the word first, through nativeClassOf,
    // which takes a class the runtime made by its shape and registers it for
    // good. About one run in 250 the address was a pointer to a metaclass
    // (the last word of a metaclass's class_rw_t, on the Mac's malloc),
    // which has that shape: the address became a class, messageable() said
    // yes, the arm was skipped and class_getName on it faulted in the
    // launcher. An XML library of the era stores into every node it makes,
    // and once its word's address passed for a class, every node after it
    // did too.
    //
    // The shape is bit 0 clear, where every packed isa has it set, with bits
    // in the high half that are not the class's: the count, and on the older
    // layouts the constant that marks a packed isa, which no plain pointer
    // has. A packed isa fails the first test, so an ordinary send pays one
    // compare, and only an instance this session made and has not seen
    // deallocated is asked about. Where the word names a class the instance
    // may become, the isa is rebuilt here and the send goes on with an
    // instance of that class. Where it does not, the receiver is guest bytes
    // for this send, and nothing reads a class out of its word:
    // receiverNativeClass and receiverIsObject answer for it without looking,
    // and the arms below refuse it as before. A store into a plain pointer isa
    // leaves nothing this can see, and is left to the arm -- which it now
    // reaches, since nothing in the window passes for a class by its shape
    // (see mayBeRuntimeMade), so neither does such a word.
    //
    // The word is read here once for the census as well, so that a receiver
    // in the window is still read once a send.
    const void* census_class = nullptr;
    {
        const uint8_t* const p = static_cast<const uint8_t*>((const void*)receiver);
        uintptr_t isa = 0;
        if (p < memory_.base() || p >= memory_.base() + GuestMemory::kAddressSpace) {
            census_class = receiverNativeClass();
        } else if (readIsa(p, &isa)) {
            if (__builtin_expect(!(isa & 1), 0) &&
                (isa & ~isaClassMask() & 0xffffffff00000000ull) && isLiveGuestInstance(p)) {
                const uint32_t at = static_cast<uint32_t>(p - memory_.base());
                if (Class cls = classTheGuestStored(static_cast<uint32_t>(isa), at)) {
                    isa = reclassAsTheGuestStored(at, cls);
                } else {
                    stored_isa = p;
                }
            }
            // In the window, so not by its shape: see mayBeRuntimeMade.
            if (p != stored_isa) census_class = nativeClassInIsa(isa, false);
        }
    }

    // Counted here, where every send passes exactly once, and not beside the
    // twenty-eight places that bump messages_. See selector_counts_.
    // Keyed by class and selector, because which object is being asked is half
    // of what a loop is: -render on a scene manager and -render on a sprite are
    // different facts, and the name alone cannot tell them apart.
    //
    // The class through nativeClassOf -- nativeClassInIsa of the word read
    // above, for a receiver in the window -- which reads the isa without being
    // able to fault and answers only a class the runtime has registered. A guest
    // Swift object carries the guest's own metadata in its first word, and
    // object_getClassName on one of those ended the process inside
    // objc_class::demangledName, in a census line that exists to make a log
    // readable. The name is asked for only when a report is written; see
    // sendName.
    {
        const SendKey key{census_class, sel_name};
        ++selector_counts_[key];
        recent_sends_[recent_send_at_++ % kRecentSends] = key;
    }
    // Which scene a guest has just built, said once each.
    //
    // A guest of this shape is a state machine of scenes, and when it stops the
    // first thing worth knowing is which one it stopped in. Nothing else says:
    // the classes are the guest's own, and the census above only prints when
    // the guest has stopped drawing -- a scene that shows its loading screen
    // for ever is drawing. Beside the census because that is demonstrably the
    // point every send passes, guest to guest included.
    // -[NSInvocation setArgument:atIndex:] and -getArgument:atIndex:
    //
    // Both take a bare `void *` and move sizeof(the argument's own type) bytes
    // through it -- and which type that is comes from the *invocation's*
    // signature, not from this send's. `void *` is the whole of what the
    // selector says, so nothing else on the path can know.
    //
    // Two things went wrong at once. A guest word is four bytes and an id is
    // eight, so Foundation read four bytes of guest memory the guest never
    // reserved; and the word itself is a guest address that nothing had
    // translated. A guest puts a heap address into an invocation, hands it to
    // +[NSTimer scheduledTimerWithTimeInterval:invocation:repeats:], and
    // NSTimer's -retainArguments sends objc_retain to it. That fault is above
    // this bridge's boundary: the launcher goes with the app.
    //
    // The class is read rather than asked, because asking a pointer what it is
    // is how every host crash here has started.
    //
    // -getReturnValue: and -setReturnValue: are the same shape with the
    // signature's return type in place of an argument's, and had the same
    // fault. A guest that hands its delegate's
    // -connection:willSendRequest:redirectResponse: to the main thread as an
    // invocation (DDInvocationGrabber) reads the request back with
    // -getReturnValue: into a four-byte local: Foundation wrote a host pointer
    // eight bytes wide there, the guest returned its low half to CFNetwork as
    // the request, and the launcher died in -[CONNECTION_SessionTask
    // _timeoutInterval].
    const bool for_return = (cs.flags & CachedSel::kSpecialCase) &&
                            (!strcmp(sel_name, "getReturnValue:") ||
                             !strcmp(sel_name, "setReturnValue:"));
    if (receiver && (cs.flags & CachedSel::kSpecialCase) &&
        (!strcmp(sel_name, "setArgument:atIndex:") ||
         !strcmp(sel_name, "getArgument:atIndex:") || for_return)) {
        bool is_inv = false;
        for (Class c = object_getClass(receiver); c && !is_inv;
             c = class_getSuperclass(c)) {
            if (c == [NSInvocation class]) is_inv = true;
        }
        NSMethodSignature* isig = nil;
        if (is_inv) {
            @try {
                isig = [(NSInvocation*)receiver methodSignature];
            } @catch (NSException*) {
                isig = nil;
            }
            forgetReceiverClass();
        }
        const uint32_t gptr = cpu.r[2];
        const int32_t idx = for_return ? -1 : static_cast<int32_t>(cpu.r[3]);
        if (isig && gptr &&
            (for_return ? isig.methodReturnLength > 0 &&
                              *isig.methodReturnType != 'v'
                        : idx >= 0 &&
                              static_cast<NSUInteger>(idx) < isig.numberOfArguments)) {
            const bool setting = sel_name[0] == 's';
            const char* at = for_return ? isig.methodReturnType
                                        : [isig getArgumentTypeAtIndex:
                                              static_cast<NSUInteger>(idx)];
            NSInvocation* inv = (NSInvocation*)receiver;
            auto put = [&](void* from) {
                if (for_return) [inv setReturnValue:from];
                else [inv setArgument:from atIndex:static_cast<NSUInteger>(idx)];
            };
            auto take = [&](void* into) {
                if (for_return) [inv getReturnValue:into];
                else [inv getArgument:into atIndex:static_cast<NSUInteger>(idx)];
            };
            if (*at == kEncStruct) {
                // The same two layouts every struct argument has here.
                std::vector<Field> fields;
                const char* sp = at;
                if (flattenStruct(sp, fields, false)) {
                    const uint32_t gsize = guestStructSize(fields);
                    std::vector<uint8_t> gbuf(gsize + 4, 0);
                    std::vector<uint8_t> nbuf(nativeStructSize(fields) + 8, 0);
                    if (setting) {
                        for (uint32_t o = 0; o < gsize; o += 4) {
                            uint32_t w = memory_.read<uint32_t>(gptr + o);
                            memcpy(gbuf.data() + o, &w, 4);
                        }
                        guestStructToNative(fields, gbuf.data(), nbuf.data());
                        put(nbuf.data());
                    } else {
                        take(nbuf.data());
                        nativeStructToGuest(memory_, fields, nbuf.data(), gbuf.data());
                        for (uint32_t o = 0; o < gsize; o += 4) {
                            uint32_t w;
                            memcpy(&w, gbuf.data() + o, 4);
                            memory_.write<uint32_t>(gptr + o, w);
                        }
                    }
                    returnToGuest(interpreter, 0);
                    result.handled = true;
                    return result;
                }
            } else {
                const char* tp = at;
                ArgType t = parseType(tp);
                // Eight bytes whatever the type: setArgument: copies as many
                // as the type is wide and never more, and a cell that is never
                // narrower cannot be read past. This is the bug in its
                // smallest form.
                uint64_t cell = 0;
                if (setting) {
                    const uint32_t word = memory_.read<uint32_t>(gptr);
                    if (t.is_object || t.is_opaque) {
                        void* obj = t.is_object ? objectOrBlockFor(word) : objectFor(word);
                        // A word that is no object goes in as it is, for the
                        // method the guest means it for; what would retain it
                        // or message it finds nil. See Ios32WordInvocation. A
                        // return value has nobody to read it but the guest and
                        // the invocation's own -retain, so that one is nil.
                        const bool foreign = t.is_object && word && (!obj || cannotBeAnObject(obj));
                        if (foreign) {
                            if (!obj) obj = memory_.host(word);
                            if (for_return || !Ios32CarryAWord(inv, static_cast<NSUInteger>(idx), word)) {
                                static std::atomic<int> refused{0};
                                if (refused.fetch_add(1) < 20) {
                                    NSLog(@"ios32: invocation argument %d is %#x, "
                                          @"which cannot be an object; nil instead",
                                          idx, word);
                                }
                                obj = nullptr;
                            }
                        }
                        if (!foreign && !for_return) Ios32CarryNoWord(inv, static_cast<NSUInteger>(idx));
                        cell = reinterpret_cast<uint64_t>(obj);
                    } else if (t.is_block) {
                        cell = reinterpret_cast<uint64_t>(
                            blockFor(word, sel_name));
                    } else if (t.is_selector) {
                        const std::string n = guestString(word);
                        cell = n.empty() ? 0
                                         : reinterpret_cast<uint64_t>(
                                               (void*)sel_registerName(n.c_str()));
                    } else if (t.is_pointer) {
                        cell = word ? reinterpret_cast<uint64_t>(memory_.host(word))
                                    : 0;
                        // A token is its object; see the '^' argument below.
                        if (isHandle(word)) {
                            if (void* o = objectFor(word)) {
                                cell = reinterpret_cast<uint64_t>(o);
                            }
                        }
                    } else if (t.guest_size == 8) {
                        cell = memory_.read<uint64_t>(gptr);
                    } else if (t.native == &ffi_type_double) {
                        // A CGFloat: four bytes that are a float, not the low
                        // half of a double.
                        float f;
                        memcpy(&f, &word, 4);
                        const double d = f;
                        memcpy(&cell, &d, 8);
                    } else if (t.native == &ffi_type_sint64) {
                        cell = static_cast<uint64_t>(static_cast<int64_t>(
                            static_cast<int32_t>(word)));
                    } else {
                        cell = word;
                    }
                    put(&cell);
                } else {
                    take(&cell);
                    uint32_t word;
                    if (t.is_object || t.is_opaque || t.is_block) {
                        word = handleFor(reinterpret_cast<void*>(cell));
                    } else if (t.is_selector) {
                        word = cell ? guestSelector(
                                          sel_getName((SEL)(void*)cell))
                                    : 0;
                    } else if (t.guest_size == 8) {
                        memory_.write<uint64_t>(gptr, cell);
                        returnToGuest(interpreter, 0);
                        result.handled = true;
                        return result;
                    } else if (t.native == &ffi_type_double) {
                        double d;
                        memcpy(&d, &cell, 8);
                        const float f = static_cast<float>(d);
                        memcpy(&word, &f, 4);
                    } else if (t.is_pointer &&
                               existingHandleFor(reinterpret_cast<void*>(cell))) {
                        word = existingHandleFor(reinterpret_cast<void*>(cell));
                    } else if (t.is_pointer) {
                        // The word -setArgument: was handed, which went in as
                        // base + word above: the word again, and not the low
                        // half of the address (narrowPointer).
                        const void* p = reinterpret_cast<const void*>(static_cast<uintptr_t>(cell));
                        word = memory_.holds(p) ? guestWordFor(p) : narrowPointer(memory_, cell);
                    } else {
                        word = static_cast<uint32_t>(cell);
                    }
                    // As wide as the type and no wider. A BOOL or a short is
                    // a byte or two of the guest's, and the guest's compiler
                    // packs the next thing right after it: TuneIfa reads
                    // -isAdvertisingTrackingEnabled with -getReturnValue: into
                    // the one byte below its saved r8, and four bytes put
                    // zero in r8 for its caller, which faulted on it inside
                    // +[TuneDeferredDplinkr initialize].
                    const size_t width = t.native ? t.native->size : 4;
                    if (width == 1) memory_.write<uint8_t>(gptr, static_cast<uint8_t>(word));
                    else if (width == 2) memory_.write<uint16_t>(gptr, static_cast<uint16_t>(word));
                    else memory_.write<uint32_t>(gptr, word);
                }
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
        // Anything this could not read -- a receiver that is not an
        // invocation, an index past the end, a struct it could not lay out --
        // falls through to the ordinary path, which is what happened before.
    }
    if (receiver && (cs.flags & CachedSel::kSpecialCase) &&
        strcmp(sel_name, "initWithManager:") == 0) {
        static std::set<std::string> said;
        const void* rc = receiverNativeClass();
        if (!rc || !isRegisteredClass(rc)) return result;
        const char* cls = class_getName((Class)const_cast<void*>(rc));
        if (said.size() < 24 && said.insert(cls).second)
            NSLog(@"ios32: the guest built %s", cls);
    }
    // What -superview answers, said once.
    //
    // A guest may ask for it once per frame, in the same breath as -render,
    // and draw nothing: a view that believes it is not in a hierarchy is the
    // ordinary reason a render method returns without drawing. The bridge
    // re-parents a guest's window onto the launcher's scene (see adoptWindow),
    // so whether that left a view without a superview is a question about this
    // code and not about the guest.
    // What -timestamp answers, a few times.
    //
    // The guest's fade is a state machine driven by elapsed time, and it never
    // finishes. A clock that does not advance is the ordinary reason: the fade
    // computes now-minus-start every frame, gets zero every frame, and waits
    // for a fraction of a second that never passes.
    if (recv_handle == 0) {
        // Messaging nil is legal and yields zero -- but a nil receiver where the
        // guest expected an object is invisible otherwise, so say so.
        if (trace_out_ < traceLimit()) {
            ++trace_out_;
            NSLog(@"ios32:    [nil %s]", sel_name);
        }
        cpu.r[0] = 0;
        cpu.r[1] = 0;
        cpu.pc() = cpu.lr() & ~1u;
        result.handled = true;
        return result;
    }
    if (!receiver) {
        // The most likely cause by far: a framework class this host does not
        // have, whose import trap was never replaced with a real object.
        //
        // Answered as nil, which is what a class that is not there is to a
        // send: a weakly linked class reads as nil on a system without it,
        // and the private frameworks an app of this era reached into
        // (AOSNotifySession, for one) are simply gone from this one.
        // Refused, the send ended the guest's launch; as nil, the guest asks
        // -respondsToSelector:, is told no, and goes on without the service.
        if (Loader::isTrap(recv_handle)) {
            uint32_t idx = loader_.importIndexForTrap(recv_handle);
            const std::string what = idx < loader_.imports().size()
                                         ? loader_.imports()[idx].symbol
                                         : std::string("?");
            static std::set<std::string> said;
            if (said.size() < 32 && said.insert(what).second)
                NSLog(@"ios32: %s is not on this system; [%s %s] is a send to nil",
                      what.c_str(), what.c_str(), sel_name);
            cpu.r[0] = 0;
            cpu.r[1] = 0;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        } else {
            // A pool the guest drained and then sends -release, as a guest can
            // do every frame: `[pool drain]; [pool release];`. -drain is the
            // pool's end and the handle went with it, but on the phone of its
            // day the pool object outlived its drain -- Foundation kept them in
            // a per-thread cache -- and the release did nothing. Refused, the
            // send ended the guest's render loop after its first frame.
            //
            // And one that never releases it: a render thread makes one pool
            // before its loop and sends it -drain at the end of every frame.
            // The record of a drained pool was dropped by whichever of the
            // four came first, so the second frame's -drain was answered and
            // the third's refused. It is the -release that ends the pool;
            // the others leave the record for the next. See noteDrainedPool.
            bool drained = false;
            if (strcmp(sel_name, "release") == 0 || strcmp(sel_name, "drain") == 0 ||
                strcmp(sel_name, "retain") == 0 || strcmp(sel_name, "autorelease") == 0) {
                std::lock_guard<std::mutex> lock(guest_pools_mutex_);
                drained = drainedPoolAsked(recv_handle, strcmp(sel_name, "release") == 0);
            }
            if (drained) {
                static uint32_t said = 0;
                if (++said <= 3)
                    NSLog(@"ios32: -%s of a pool the guest already drained "
                          @"(%#x); nothing to do",
                          sel_name, recv_handle);
                ++messages_;
                returnToGuest(interpreter, sel_name[0] == 'r' && sel_name[2] == 't'
                                          ? recv_handle
                                          : 0u);
                result.handled = true;
                return result;
            }
            char buf[160];
            snprintf(buf, sizeof buf,
                     "receiver %#x is not a live object handle, sending %s "
                     "(from %#x)",
                     recv_handle, sel_name, cpu.lr() & ~1u);
            result.error = buf;
        }
        return result;
    }
    // Whether the receiver is an object, asked once a send.
    //
    // The six blocks below each turn a receiver that is no object into one,
    // or answer for it, or refuse it, and each opens by asking: messageable()
    // of a receiver in the guest's window reads its first word and asks
    // whether that is a registered class, a lock and a lookup, and an
    // ordinary send -- whose receiver is an object -- asked it six times to
    // be told yes six times and enter none of them.
    //
    // A yes is kept, and only a yes. Nothing runs between the blocks but
    // their own bodies, which a yes skips, so a yes cannot have changed by
    // the next one. A no is asked again every time, as it was: the blocks
    // replace the receiver (a protocol, a block), write its first word (an
    // isa the guest wrote itself, an instance made by hand) and register
    // classes on the way (guestBytesClass), and what they have made of it is
    // the next block's question.
    //
    // A receiver whose isa is a guest's store naming no class it may have
    // (stored_isa) is no object for this send without being asked:
    // messageable() would read a class out of the word.
    bool receiver_is_object = false;
    auto receiverIsObject = [&] {
        if (!receiver_is_object)
            receiver_is_object = (const void*)receiver != stored_isa && messageable(receiver);
        return receiver_is_object;
    };
    if (!receiverIsObject()) {
        // A protocol as the receiver of a send, which nothing here answered.
        //
        // @protocol(Foo) is the address of a protocol_t the guest's own image
        // carries, and the word an object keeps its isa in is zero in every
        // one of them: libobjc fills that in when it reads the image and this
        // side deliberately never does, because the record is a 32-bit layout
        // the host runtime must not be handed -- readProtocolArg says what
        // happened the once it was. So messageable says no, and a refused send
        // ends the callback it was in.
        //
        // Muneris keeps the protocol a broadcast goes to in an ivar and retains
        // it, and +[Muneris application:didFinishLaunchingWithOptions:] is the
        // first statement of an app's own delegate method -- so the retain ends
        // the delegate's -application:didFinishLaunchingWithOptions: before its
        // view controller, its navigation controller, its
        // -setRootViewController: and its -makeKeyAndVisible. An adopted window
        // with nothing in it, which is a black screen. The same store is
        // reached from five lifecycle callbacks and ends every one of them.
        //
        // Guarded twice over, because every word about to be refused reaches
        // here and most of them really are guest bytes: readProtocolArg
        // requires a readable name where a protocol_t keeps one, and the isa
        // has to be the zero that says libobjc has not touched this record.
        // The size field is the third: it is the one field of the structure
        // that describes the structure rather than the declaration, and it
        // reads 40, 44, 48 or 52 depending on how much the runtime of the day
        // had grown. A record of some other size is left to the refusal below,
        // which is exactly today's behaviour -- this may only turn refusals
        // into answers, never the other way about.
        const ProtocolArg proto = readProtocolArg(recv_handle);
        bool is_protocol = proto.guest != 0 && !proto.name.empty() &&
                           memory_.read<uint32_t>(recv_handle) == 0;
        if (is_protocol) {
            const uint32_t size = memory_.read<uint32_t>(recv_handle + 32);
            is_protocol = size == 40 || size == 44 || size == 48 || size == 52;
        }
        if (is_protocol) {
            static std::set<std::string> said;
            if (said.size() < 24 && said.insert(proto.name).second) {
                NSLog(@"ios32: the guest messages @protocol(%s) itself",
                      proto.name.c_str());
            }
            // Reference counting is answered here rather than forwarded, so
            // that the guest's own word goes back. A protocol is not
            // allocated and cannot be freed; what matters is that the caller
            // stores what -retain returns and hands that same word to
            // -conformsToProtocol: later, where readProtocolArg answers for
            // the address. A host Protocol handed back instead would be a
            // different word than the one the image carries.
            if (!stret) {
                const bool itself = strcmp(sel_name, "retain") == 0 ||
                                    strcmp(sel_name, "autorelease") == 0 ||
                                    strcmp(sel_name, "self") == 0;
                const bool counted = strcmp(sel_name, "retainCount") == 0;
                if (itself || counted || strcmp(sel_name, "release") == 0) {
                    // A retain count no release can reach zero, which is what
                    // the runtime answers for anything it will not free.
                    cpu.r[0] = itself ? recv_handle : (counted ? UINT32_MAX : 0u);
                    cpu.r[1] = 0;
                    cpu.pc() = cpu.lr() & ~1u;
                    result.handled = true;
                    return result;
                }
            }
            // Everything else is a question about the declaration, and the
            // host's Protocol of the same name is a real object of the
            // runtime's own layout that can answer it. Made if the runtime
            // does not have one, the same way addGuestProtocols makes one for
            // a guest's own protocols.
            Protocol* host = (Protocol*)proto.host;
            if (!host) host = (Protocol*)hostProtocolForGuest(proto.guest, 0);
            if (host) receiver = (id)host;
        }
    }
    // An instance whose isa the guest wrote itself: `self->isa = X`, which
    // 32-bit manual-retain code could spell and which reclassed the object,
    // an isa being one pointer there. An XML library of 2009-2011 does it in
    // the initialiser every node goes through -- `[[Node alloc] init...]`,
    // then the isa becomes the element class or the document class according
    // to what the parser's node is -- and autoreleases the result. Here the
    // isa is eight bytes and not a plain pointer: the store replaces the low
    // half with a guest class_t's address and leaves the high half, which is
    // the retain count and the top of the class it was. That names no class,
    // so the -autorelease was refused as guest bytes and the callback reading
    // the document ended there.
    //
    // So the store is given the meaning it had. The low half is known to be
    // the guest's, and what it replaced is known too, all but two bits: the
    // class, which is being replaced; the bit that says the word is packed,
    // which the high half answers (a packed isa keeps a count or a constant
    // up there, a plain pointer nothing but the class); and whether the
    // object has associations, or weak references on the layout that keeps
    // that bit low, which are lost -- both are clear in an object reclassed
    // in its initialiser, and an object that had either keeps them past its
    // -dealloc, which is a leak and not a fault. The word is put back as a
    // valid isa of the new class with the count it had, and object_setClass
    // is then asked for that class, for whatever else the runtime does when
    // a class changes (+initialize, and has_cxx_dtor where the isa has one).
    //
    // Only for an instance this session made in the window and has not seen
    // deallocated, and only for a class it may become: see
    // classTheGuestStored and reclassAsTheGuestStored, which do it.
    //
    // Most of it is done before the census, by the shape a store into a
    // packed isa leaves (see stored_isa), and has been by the time this is
    // reached. What is left here is the store into an isa that was a plain
    // pointer, which keeps nothing above the class for that shape to show,
    // and is seen only once messageable() has said the word names no class.
    // Ahead of the two arms below because the bytes are neither made by hand
    // nor the guest's own layout: they are an object of this side's making.
    if (!receiverIsObject() && (const void*)receiver != stored_isa && recv_handle >= 0x1000 &&
        recv_handle % 8 == 0 && !isHandle(recv_handle) && memory_.isMapped(recv_handle) &&
        memory_.regionEnd(recv_handle) >= static_cast<uint64_t>(recv_handle) + 8 &&
        !(memory_.read<uint64_t>(recv_handle) & ~isaClassMask() & 0xffffffff00000000ull) &&
        isLiveGuestInstance(memory_.host(recv_handle))) {
        if (Class cls = classTheGuestStored(memory_.read<uint32_t>(recv_handle), recv_handle)) {
            reclassAsTheGuestStored(recv_handle, cls);
            receiver = (id)memory_.host(recv_handle);
        }
    }
    // An instance the guest made by hand: zeroed bytes from its own calloc,
    // with one of its own classes written into the first word. JSONKit's
    // older _JKDictionaryCreate and _JKArrayCreate do exactly that --
    // `dictionary->isa = _JKDictionaryClass`, the class it asked objc_getClass
    // for when its constructor ran -- and send -init next. The newer JSONKit
    // goes through object_setClass, which is answered in place already (see
    // there); this is the same answer for the spelling that never calls
    // anything. Without it every JSON reply such a guest parses is refused as
    // guest bytes in -connectionDidFinishLoading:.
    //
    // Only for a class the guest defined, only where the word after the isa
    // is still zero -- which a host isa needs, being twice as wide -- and
    // only where the block can hold the instance. The block stays the
    // guest's, freed by the guest's free(), as with object_setClass.
    //
    // And not bytes in a frame whose class has no ivars: nothing is made by
    // hand in a frame, and a zero after such an isa there is the flags word
    // of a block literal of the guest's own runtime that captured nothing
    // with a helper. Those are the arm after this one's.
    if (!receiverIsObject() && !super && recv_handle >= 0x1000 &&
        recv_handle % 8 == 0 && !isHandle(recv_handle) && memory_.isMapped(recv_handle) &&
        memory_.regionEnd(recv_handle) >= static_cast<uint64_t>(recv_handle) + 8 &&
        memory_.read<uint32_t>(recv_handle + 4) == 0 &&
        !(onGuestStack(recv_handle) && guestBytesClass(recv_handle))) {
        auto gc = guest_classes_.find(memory_.read<uint32_t>(recv_handle));
        Class cls = gc != guest_classes_.end() ? (Class)gc->second : nil;
        if (cls && !class_isMetaClass(cls) && !swiftMetadataFor((const void*)cls) &&
            memory_.regionEnd(recv_handle) >=
                static_cast<uint64_t>(recv_handle) + class_getInstanceSize(cls)) {
            if (id made = objc_constructInstance(cls, memory_.host(recv_handle))) {
                startAsAllocated(made);
                noteGuestInstance((const void*)made);
                receiver = made;
                static std::set<std::string> said;
                if (said.size() < 16 && said.insert(class_getName(cls)).second) {
                    NSLog(@"ios32: %s at %#x was made by hand (its isa written "
                          @"into its own calloc); it is an instance now",
                          class_getName(cls), recv_handle);
                }
            }
        }
    }
    // Bytes the guest laid out itself and wrote one of its own classes into,
    // where that class has no ivars: an object to the guest and to libobjc,
    // which reads the isa and runs the guest's method with the bytes as self.
    // So does this. A blocks runtime linked into the app sends its literals
    // -copy this way, and the heap copies -retain and -release; refused, each
    // ended the callback that built the block. See guestBytesClass.
    const void* bytes_class = nullptr;
    if (!receiverIsObject()) {
        if (!super) bytes_class = guestBytesClass(recv_handle);
        if (bytes_class) {
            uint32_t as_block = 0;
            if (uint32_t imp = guestBytesImp(bytes_class, (const void*)sel, &as_block)) {
                static std::set<std::string> said;
                if (said.size() < 16 && said.insert(class_getName((Class)bytes_class)).second) {
                    NSLog(@"ios32: %#x is the guest's own bytes with its class %s first; "
                          @"-%s is that class's method, run on the bytes as they are",
                          recv_handle, class_getName((Class)bytes_class), sel_name);
                }
                ++messages_;
                ++guest_bytes_sends_;
                // A block implementation takes the literal where self was and
                // self after it, as for an instance.
                if (as_block) {
                    cpu.r[recv_reg] = as_block;
                    cpu.r[recv_reg + 1] = recv_handle;
                }
                cpu.pc() = imp & ~1u;
                result.handled = true;
                return result;
            }
            // What NSObject answers from the isa and the address alone, where the
            // guest's class leaves it to NSObject. The rest of NSObject reads and
            // writes an object this side would have had to make, and is refused
            // below with the class named.
            //
            // -autorelease among them, as itself and with nothing put in a pool:
            // the release the pool would send later is the guest's own method,
            // and a drain is no place to enter the guest from. The bytes keep
            // that one reference for good, as a block this side copies does.
            if (!stret) {
                auto is = [&](const char* name) { return strcmp(sel_name, name) == 0; };
                Class own = (Class)bytes_class;
                const uint32_t arg = cpu.r[2];
                bool answered = true;
                uint32_t answer = 0;
                if (is("self") || is("autorelease") || is("hash")) {
                    answer = recv_handle;
                } else if (is("class")) {
                    answer = handleFor((void*)own);
                } else if (is("superclass")) {
                    answer = handleFor((void*)class_getSuperclass(own));
                } else if (is("isProxy")) {
                    answer = 0;
                } else if (is("isEqual:")) {
                    answer = arg == recv_handle;
                } else if (is("isKindOfClass:") || is("isMemberOfClass:")) {
                    void* asked = arg ? objectFor(arg) : nullptr;
                    if (asked && !(messageable(asked) && object_isClass((id)asked))) asked = nullptr;
                    answer = !asked                    ? 0
                             : is("isMemberOfClass:") ? asked == (void*)own
                                                      : classDescendsFrom((const void*)own, (Class)asked);
                } else if (is("respondsToSelector:")) {
                    const CachedSel& asked = cachedSelector(arg);
                    answer = asked.sel && class_respondsToSelector(own, (SEL)asked.sel);
                } else {
                    answered = false;
                }
                if (answered) {
                    ++messages_;
                    returnToGuest(interpreter, answer);
                    result.handled = true;
                    return result;
                }
            }
        }
    }
    if (!receiverIsObject()) {
        // A guest block is an object to the guest, and the memory management
        // it is sent is answered the way libobjc answers it: a literal on the
        // stack or in __DATA keeps itself, so retain and autorelease are the
        // block and release is nothing, and a heap copy of ours is counted as
        // NSMallocBlock counts its own (see block_counts.mm) -- -retain and
        // -copy one more reference, -release one fewer, and -autorelease one
        // fewer when the guest's pool drains. Here on the refusal path rather than among the special
        // cases, because these three are most of all sends there are and the
        // block only needs answering where messageable() has said no -- which
        // it does where the __NSConcreteStackBlock cell is a guest-heap word,
        // as in a guest whose Facebook SDK autoreleases its copied
        // handlers in -connectionDidFinishLoading:.
        if (!super && !stret && isGuestBlockLiteral(recv_handle)) {
            if (isCountedGuestBlock(recv_handle)) {
                const bool more = !strcmp(sel_name, "retain") || !strcmp(sel_name, "copy") ||
                                  !strcmp(sel_name, "copyWithZone:");
                const bool fewer = !strcmp(sel_name, "release");
                const bool later = !strcmp(sel_name, "autorelease");
                if (more || fewer || later) {
                    if (more) retainGuestBlock(recv_handle);
                    else if (fewer) releaseGuestBlock(recv_handle, "-release");
                    else autoreleaseGuestBlock(recv_handle);
                    ++messages_;
                    returnToGuest(interpreter, fewer ? 0 : recv_handle);
                    result.handled = true;
                    return result;
                }
            }
            const bool keeps = !strcmp(sel_name, "retain") ||
                               !strcmp(sel_name, "autorelease") ||
                               ((!strcmp(sel_name, "copy") ||
                                 !strcmp(sel_name, "copyWithZone:")) &&
                                (memory_.read<uint32_t>(recv_handle + 4) &
                                 static_cast<uint32_t>(kBlockIsGlobal)));
            if (keeps || !strcmp(sel_name, "release")) {
                // Kept, where it is the literal of a host block this side
                // holds no reference to: see keepUnownedNativeBlock.
                if (keeps) guestKeepsNativeBlock(recv_handle);
                ++messages_;
                returnToGuest(interpreter, keeps ? recv_handle : 0);
                result.handled = true;
                return result;
            }
            // And -copy of a literal still on the stack, which is
            // _Block_copy spelled as a message -- what an MRC caller of the
            // era wrote -- and answered as objc_retainBlock answers it.
            // Refused, it ended the callback: a guest can copy
            // a stack block in -application:didFinishLaunchingWithOptions:.
            if (!strcmp(sel_name, "copy") || !strcmp(sel_name, "copyWithZone:")) {
                uint32_t copy = recv_handle;
                blockCopyForGuest(recv_handle, &copy);
                ++messages_;
                returnToGuest(interpreter, copy);
                result.handled = true;
                return result;
            }
            // Anything else the guest sends a block is a method it added to
            // NSObject or NSBlock in a category -- cocos2d's
            // -performBlockOnThread:withObject:waitUntilDone: is sent to the
            // block it runs -- and that method reads self as the block it
            // is. So it runs on the literal itself, where the guest's code
            // can call through it. A guest whose main loop sends it to a
            // global block every frame was refused each time. The global
            // block class is the storage Block.h declares for it.
            static Class const global_block = ios32::globalBlockClass();
            for (Class c = global_block; c; c = class_getSuperclass(c)) {
                auto it = guest_imps_.find({(const void*)c, (const void*)sel});
                if (it == guest_imps_.end()) continue;
                ++messages_;
                cpu.pc() = it->second & ~1u;
                result.handled = true;
                return result;
            }
            // And a framework's method, on the host block the literal stands
            // for: -performSelector:withObject:afterDelay: and the like. As
            // an object, so a block with no signature has one too: a guest
            // asks its block -methodSignatureForSelector: for a method its
            // category put on NSObject, and NSObject answers that.
            if (void* host_block = blockFor(recv_handle, sel_name, /*hold=*/true))
                receiver = (id)host_block;
        }
    }
    if (!receiverIsObject()) {
        // With the return address, which is the whole of what is actionable
        // here. A refused send ends the callback it was in and the report says
        // only which selector went to what -- and a word that is not an object
        // came from somewhere, so the question is always which guest function
        // computed it. A fault report walks r7 and names the chain; this path
        // never faults, so nothing named anything: `receiver 0x6f6e6e61 is
        // guest bytes` -- four bytes of ASCII -- with no way to tell which of
        // the app's own methods had read a string as a pointer.
        char buf[448];
        int at = snprintf(buf, sizeof buf,
                          "receiver %#x is guest bytes rather than an object, sending %s "
                          "(from %#x)",
                          recv_handle, sel_name, cpu.lr() & ~1u);
        // And the class, where the bytes do start with one of the guest's
        // own and it has no method of the guest's for this selector: the
        // send wanted NSObject's, which needs an object this side made.
        if (bytes_class && at > 0 && static_cast<size_t>(at) < sizeof buf) {
            const int more = snprintf(buf + at, sizeof buf - at,
                                      "; its isa is the guest's own %s, which has no "
                                      "method of the guest's for it",
                                      class_getName((Class)bytes_class));
            if (more > 0) at += more;
        }
        // And the bytes, which is what says what it was meant to be. A block
        // literal that did not pass for one reads isa, flags, reserved,
        // invoke and descriptor here, and the stack block's isa beside them
        // says which of the tests it failed; without them a block handler is
        // refused as "guest bytes" with nothing else to go on.
        if (at > 0 && static_cast<size_t>(at) < sizeof buf &&
            memory_.regionEnd(recv_handle) >= static_cast<uint64_t>(recv_handle) + 20) {
            snprintf(buf + at, sizeof buf - at,
                     "; it holds %08x %08x %08x %08x %08x, a stack block's isa is %08x",
                     memory_.read<uint32_t>(recv_handle), memory_.read<uint32_t>(recv_handle + 4),
                     memory_.read<uint32_t>(recv_handle + 8),
                     memory_.read<uint32_t>(recv_handle + 12),
                     memory_.read<uint32_t>(recv_handle + 16), stack_block_isa_);
        }
        result.error = buf;
        return result;
    }
#if TARGET_OS_IPHONE
    // A scale the guest chose for itself, which its GL layer then keeps; one
    // it never chose is CAEAGLLayer's 1. See metalGlNoteScaleChosen. Noted on
    // the way in rather than after the send: a CGFloat argument takes a path
    // of its own out of here, and a -setContentScaleFactor:2 sent from
    // -initWithCoder: was never seen afterwards.
    if ((cs.flags & CachedSel::kSpecialCase) &&
        (strcmp(sel_name, "setContentScaleFactor:") == 0 ||
         strcmp(sel_name, "setContentsScale:") == 0)) {
        id r = (id)receiver;
        if ([r isKindOfClass:[UIView class]])
            metalGlNoteScaleChosen((__bridge void*)((UIView*)r).layer);
        else if ([r isKindOfClass:[CALayer class]])
            metalGlNoteScaleChosen(receiver);
        forgetReceiverClass();
    }
#endif
    if (!sel) {
        // With everything that says where the word came from, for the reason
        // the receiver message above carries it: a selector is the address of
        // its own name, so a word that is not one was either never a selector
        // or is a selector belonging to an image whose selrefs nobody aimed.
        // Which of those it is, is decided by where the pointer points --
        // inside the guest's window at all, and above or below the base the
        // libraries load at -- and by whether there are bytes there.
        //
        // A Swift guest carrying a dozen dylibs of its own can stop before its
        // delegate runs with this error, and the message said none of that.
        const uint32_t p = cpu.r[sel_reg];
        const uint32_t end = memory_.regionEnd(p);
        char peek[24] = "unmapped";
        if (end > p) {
            unsigned n = end - p < 6 ? static_cast<unsigned>(end - p) : 6;
            int at = 0;
            for (unsigned i = 0; i < n; ++i) {
                at += snprintf(peek + at, sizeof peek - at, "%02x",
                               memory_.read<uint8_t>(p + i));
            }
        }
        char buf[192];
        snprintf(buf, sizeof buf,
                 "selector %#x is not the address of a name (%s, %s the "
                 "libraries' base, bytes %s), from %#x%s",
                 p, end > p ? "mapped" : "not mapped",
                 p >= kLibraryBase ? "above" : "below", peek, cpu.lr() & ~1u,
                 guestCallChain(cpu.r[7]).c_str());
        result.error = buf;
        return result;
    }

    // A send to a corpse: an instance the guest freed and still holds, whose
    // isa recycleInstance wrote the corpse class over, or the shared one a
    // dead guest's callers are handed. Answered here with zero, and nothing
    // of the arguments read.
    //
    // The class that knew this selector went with the instance. Ios32Corpse
    // answers -methodSignatureForSelector: for anything with "an object, from
    // four objects", which is what a framework winding down needs and is not
    // what the guest passed: the send below marshals by that signature, so
    // four words the caller never wrote -- whatever its registers and its
    // stack held -- were each resolved as an object. A guest's controller can
    // keep an assigned pointer to an instance it has freed and send it a
    // getter of no arguments from a web view's failure callback; when one of
    // the four words was an audio queue's token, the launcher ended in
    // object_getClass of what that stands for. A zero is what the forwarding
    // answered anyway, and on a device the send would have ended the app.
    //
    // Only what the corpse has no method of its own for. -retain, -release,
    // -dealloc and the rest of what it and NSObject implement have signatures
    // that are theirs, and go on to be answered as they were.
    //
    // Told apart without reading a host address: in the window by the word
    // messageable() has just read, outside it by being the shared one.
    {
        static Class const corpse_class = objc_getClass("Ios32Corpse");
        const uint8_t* rp = reinterpret_cast<const uint8_t*>(receiver);
        bool corpse = false;
        if (rp >= memory_.base() && rp < memory_.base() + GuestMemory::kAddressSpace) {
            // Half the word first. A shell is messageable with four bytes of
            // its own and no isa of this side's, so the other half is read
            // only where the first already matches and the region holds it --
            // which is asked of the region list, and so not of every send.
            const uint64_t mark = reinterpret_cast<uint64_t>(corpse_class);
            uint32_t low = 0;
            memcpy(&low, rp, sizeof low);
            if (__builtin_expect(low == static_cast<uint32_t>(mark), 0)) {
                const uint32_t at = static_cast<uint32_t>(rp - memory_.base());
                uint64_t isa = 0;
                if (memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 8) {
                    memcpy(&isa, rp, sizeof isa);
                }
                corpse = isa == mark;
            }
        } else {
            corpse = receiver == (id)[Ios32Corpse shared];
        }
        if (__builtin_expect(corpse, 0) && !class_getInstanceMethod(corpse_class, sel)) {
            static uint32_t said = 0;
            if (++said <= 20) {
                NSLog(@"ios32: -%s was sent to %#x, an instance already freed "
                      @"(Ios32Corpse); answered zero with its arguments unread "
                      @"(from %#x)",
                      sel_name, recv_handle, cpu.lr() & ~1u);
            }
            ++messages_;
            if (stret) {
                // The caller's buffer, zeroed for as many bytes as the
                // smallest struct any class of the guest's returns from this
                // selector: the one the instance had is not known any more,
                // and a byte past the caller's buffer is its frame.
                const uint32_t dst = cpu.r[0];
                uint32_t size = 0;
                for (const auto& entry : guest_imps_) {
                    if (entry.first.second != (const void*)sel) continue;
                    Method gm = class_getInstanceMethod(
                        (Class)const_cast<void*>(entry.first.first), sel);
                    const char* ge = gm ? method_getTypeEncoding(gm) : nullptr;
                    // 0x7b, an open brace: a struct. Not the character itself,
                    // which the source checks that count braces would read.
                    if (!ge || *ge != 0x7b) continue;
                    std::vector<Field> fields;
                    if (!flattenStruct(ge, fields, false) || fields.empty()) continue;
                    const uint32_t n = guestStructSize(fields);
                    if (n && (!size || n < size)) size = n;
                }
                if (size && memory_.isWritable(dst) && memory_.isWritable(dst + size - 1)) {
                    const std::vector<uint8_t> zero(size, 0);
                    memory_.writeBytes(dst, zero.data(), size);
                }
                returnToGuest(interpreter, dst);
            } else {
                // Both words, for a caller that reads a long long or a double.
                cpu.r[1] = 0;
                returnToGuest(interpreter, 0);
            }
            result.handled = true;
            return result;
        }
    }

    // An instance of a guest-defined class lives inside the guest window, so
    // its address alone identifies it.
    auto isGuestInstance = [&](id o) {
        const uint8_t* p = reinterpret_cast<const uint8_t*>(o);
        return p >= memory_.base() && p < memory_.base() + GuestMemory::kAddressSpace;
    };

    // `[super dealloc]` from a guest class would reach NSObject's dealloc and
    // free() an address inside the guest window. Do the teardown here instead.
    if (super && (cs.flags & CachedSel::kDealloc)) {
        const uint8_t* p = reinterpret_cast<const uint8_t*>(receiver);
        if (p >= memory_.base() && p < memory_.base() + GuestMemory::kAddressSpace) {
            // A guest -dealloc further up the chain runs first, and this is
            // the only path that can reach it. The teardown below is the end
            // of the chain, not the whole of it: `[super dealloc]` from a
            // class whose *superclass* wrote a -dealloc has to enter that one
            // before anything is destructed, and destructing here instead
            // skipped every superclass teardown a guest of this era has.
            //
            // This is [[ios32-inherited-dealloc-is-shadowed]] from the other
            // side. guestDealloc walks up for the object's own dealloc; a
            // class that defines one keeps it, and the walk its `[super
            // dealloc]` needs was never made.
            //
            // A scene whose -dealloc is a single `[super dealloc]`, under a
            // class that defines none, never reached -[CocosNode dealloc],
            // which is what releases a node's children -- so its layer was
            // never released, its own -dealloc never ran, and what that would
            // have taken out of the guest's window stayed: an empty view over
            // the bottom of every later scene, hit-testing every touch there
            // away from the GL view.
            //
            // Only through classes this bridge synthesised, for the reason
            // guestDealloc gives: above the guest's own root are UIResponder
            // and NSObject, and entering one of those hands a guest-heap
            // block to the framework's teardown.
            for (Class c = start_class; c; c = class_getSuperclass(c)) {
                if (!isSynthesisedClass((const void*)c)) break;
                auto up = guest_imps_.find({(const void*)c, (const void*)sel});
                if (up == guest_imps_.end() || !up->second) continue;
                ++messages_;
                // A super send arrives with r0 pointing at the objc_super
                // struct; the method wants self, the same as the ordinary
                // guest-to-guest path below.
                cpu.r[recv_reg] = recv_handle;
                cpu.pc() = up->second & ~1u;
                result.handled = true;
                return result;
            }
            // The other end of guestDealloc, and the block goes back the same
            // way: a guest class that reaches NSObject's dealloc through super
            // never passes through the IMP that would otherwise return it.
            // Validated first. object_getClass reads eight bytes where a
            // guest Swift object has four -- its metadata pointer, with the
            // next word above it -- and libobjc followed the result. A
            // receiver whose class this side cannot vouch for is left to the
            // ordinary path below rather than destructed on a guess.
            const void* rc = receiverNativeClass();
            if (!rc || !isRegisteredClass(rc)) goto not_super_dealloc;
            size_t size = class_getInstanceSize((Class)const_cast<void*>(rc));
            // UIKit's -dealloc is the one that would have done this; see
            // detachGuestViewForTeardown.
            detachGuestViewForTeardown(receiver);
            objc_destructInstance(receiver);
            recycleInstance(receiver, size);
            cpu.r[0] = 0;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
not_super_dealloc:

    // `[super allocWithZone:]`, which is the same hole from the other end.
    // guestAllocWithZone is installed with class_addMethod, and that does
    // nothing at all where the class already answers the selector -- which is
    // precisely the singleton idiom cocos2d and the Papaya SDK are written in:
    // +allocWithZone: overridden to hand back the shared instance, allocating
    // it through super the first time. So the one send that had to come out of
    // the guest window was the one that reached NSObject's and came back a
    // handle to the host heap, whose address no ivar arithmetic of the guest's
    // can name -- and every later message to it was declined as a dead
    // session's leftover: in a cocos2d guest, 29 across 7 classes,
    // TouchDispatcher's five among them, which is the whole of why a tap went
    // nowhere.
    if (super && (cs.flags & CachedSel::kAllocWithZone) && from_guest_class &&
        object_isClass(receiver)) {
        returnToGuest(interpreter, handleFor(guestAllocWithZone(receiver, sel, nullptr)));
        result.handled = true;
        return result;
    }

    // An instance of a dispatch class, allocated and never initialised.
    //
    // Swift's Dispatch overlay builds DispatchQueue(label:) -- and the group,
    // the semaphore and the rest -- as a convenience initialiser on the
    // imported class: objc_allocWithZone(OS_dispatch_queue) for `self`, then
    // dispatch_queue_create for the object it really returns, and
    // object_dispose of the first. The host's libdispatch traps the moment
    // anything retains such an instance -- measured: -retain on a fresh
    // +[OS_dispatch_queue allocWithZone:] is SIGTRAP -- and handing it to the
    // guest is a retain. A guest whose Reachability makes its queue that way
    // took the launcher down in _os_object_retain. The guest only ever disposes
    // of it, so it is given one placeholder that disposing of is nothing; see
    // _object_dispose.
    if (!super && (cs.flags & CachedSel::kAllocCall) && object_isClass(receiver) &&
        !isSynthesisedClass((const void*)receiver)) {
        static Class os_object = objc_getClass("OS_object");
        if (os_object && classDescendsFrom((const void*)receiver, os_object)) {
            ++messages_;
            const uint32_t word = handleFor(osObjectPlaceholder());
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 3) {
                void* back = objectFor(word);
                NSLog(@"ios32: +[%s %s] answered with the placeholder as %#x (back %p, %s)",
                      class_getName((Class)receiver), sel_name, word, back,
                      back == osObjectPlaceholder() ? "itself" : "NOT itself");
            }
            returnToGuest(interpreter, word);
            result.handled = true;
            return result;
        }
    }

    // -[UIApplication delegate] is how an app of this age reaches its own
    // controller from anywhere it happens to be: a view asks the application
    // for the delegate and immediately sends it a selector only the guest's
    // delegate class has. Under the launcher the application is the host's,
    // and so is the delegate it hands back, so every path that starts this way
    // dies on its first message -- which is every touch callback the guest has
    // and its layout with them.
    // The orientation the guest says it is drawing for.
    //
    // An app of this era was not rotated by UIKit: it drew its own scene the
    // way round it wanted and told the status bar to follow, which is what
    // this call is. The launcher had been taking the Info.plist's word for it
    // instead -- and the two can disagree. A guest that declares LandscapeRight
    // and draws for the other one comes up upside down under a chrome that has
    // turned the way the plist asked.
    //
    // The app's own statement wins, because it is the one the drawing was
    // written against; the plist only ever said which way to turn *before* the
    // app had spoken.
    // A protocol the guest names is its own protocol_t, four words wide and
    // laid out for its own runtime. Handing that address to
    // -conformsToProtocol: put the host's runtime inside it, reading a name
    // pointer eight bytes in where the guest wrote one at four: it strcmp'd
    // whatever that happened to be and took the process with it. Answered by
    // name instead, which is the one thing both runtimes agree on.
    if (!stret && (cs.flags & CachedSel::kSpecialCase) &&
        strcmp(sel_name, "conformsToProtocol:") == 0) {
        const uint32_t arg = cpu.r[2];
        Protocol* proto = nil;
        static Class const protocol_class = objc_getClass("Protocol");
        if (isHandle(arg)) {
            proto = (Protocol*)objectFor(arg);
        } else if (const void* op = opaqueFor(arg)) {
            // What objc_getProtocol and protocol_getProtocolList answered:
            // an opaque token for the host's Protocol, which is neither a
            // handle nor an address in the guest, so it was read as neither
            // and every answer was no. Only a token that stands for a
            // Protocol; the others stand for things that are no object.
            if (!opaqueThatIsNoObject(op) && object_getClass((id)op) == protocol_class)
                proto = (Protocol*)op;
        } else if (arg && memory_.isMapped(arg) &&
                   memory_.regionEnd(arg) >= static_cast<uint64_t>(arg) + 8) {
            // protocol_t: isa, name, protocols, ...
            const std::string name = guestString(memory_.read<uint32_t>(arg + 4));
            if (!name.empty()) proto = objc_getProtocol(name.c_str());
        }
        // The receiver's class is read the careful way here -- this runs
        // before msgSend has resolved one of its own.
        const void* rc = receiverNativeClass();
        Class start = nil;
        if (rc && isRegisteredClass(rc)) {
            // A class asked about itself, which is what +conformsToProtocol:
            // is, walks from the class and not from its metaclass: the
            // protocol list is on the class. Reading nativeClassOf and
            // starting there answered every such question no, however
            // carefully the list had been built.
            //
            // Unity is where that matters. Its request provider is not an
            // object -- UnityWWWRequestDefaultProvider implements the protocol
            // with a single class method, so the provider *is* the class -- and
            // +[UnityWWWConnectionDelegate
            // newRequestForHTTPMethod:url:headers:] opens by asserting that it
            // conforms. It did not, the assertion raised out of the display
            // link, and the guest spent the rest of the run saying "PlayerLoop
            // called recursively!".
            //
            // An object whose class is a metaclass is a class; that is the
            // whole of the test, and it does not message the receiver to ask.
            start = class_isMetaClass((Class)const_cast<void*>(rc))
                        ? (Class)receiver
                        : (Class)const_cast<void*>(rc);
        }
        BOOL answer = NO;
        // Walked up the chain the way the runtime would, because a class this
        // side synthesised carries the guest's protocol list and not the
        // runtime's: a no on the class itself is not an answer yet.
        for (Class c = start; proto && !answer && c; c = class_getSuperclass(c)) {
            answer = class_conformsToProtocol(c, proto);
        }
        ++messages_;
        returnToGuest(interpreter, answer ? 1u : 0u);
        result.handled = true;
        return result;
    }

#if TARGET_OS_IPHONE
    // The guest's own UIApplication: +sharedApplication answers it, its
    // [super init] is answered with itself, and what its own classes do
    // not implement is asked of the launcher's application, which is the
    // one that knows the windows and the state. See makeGuestApplication.
    //
    // Ahead of the gate below and keyed on the pointer rather than on the
    // selector, because the redirect is for any selector at all: whatever
    // UIApplication answers and the guest's subclass does not. Every app but
    // the few that made one pays a null test.
    if (guest_application_ && !stret && receiver) {
        id app = (id)guest_application_;
        if (super) {
            // Only where the send would reach UIApplication's own -init. A
            // guest class between the two that has an -init of its own runs
            // it; one that has none is passed through, which is what the
            // runtime's lookup does. Asked as "is UIApplication's the IMP
            // this lookup finds" rather than "does it start at a host class":
            // a guest's application class may sit on another guest class with
            // no -init, and its [super init] went past the test to
            // UIApplication's real one, which raised "There can only be one
            // UIApplication instance" and left the launch blocked.
            static IMP host_init =
                class_getMethodImplementation([UIApplication class], @selector(init));
            if ((cs.flags & CachedSel::kBareInit) &&
                receiver == app && strcmp(sel_name, "init") == 0 && start_class &&
                class_getMethodImplementation(start_class, @selector(init)) == host_init) {
                ++messages_;
                returnToGuest(interpreter, recv_handle);
                result.handled = true;
                return result;
            }
        } else if ((cs.more & CachedSel::kLateCase) &&
                   strcmp(sel_name, "sharedApplication") == 0 && object_isClass(receiver) &&
                   classDescendsFrom((const void*)receiver, [UIApplication class])) {
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)app));
            result.handled = true;
            return result;
        } else if (receiver == app) {
            IMP mine = class_getMethodImplementation(object_getClass(app), sel);
            IMP base = class_getMethodImplementation([UIApplication class], sel);
            if (mine == base && base != class_getMethodImplementation([NSObject class], sel)) {
                id host = UIApplication.sharedApplication;
                receiver = host;
                recv_handle = handleFor((void*)host);
                cpu.r[recv_reg] = recv_handle;
            }
        }
    }
#endif
