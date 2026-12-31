// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 6 of 9: sends answered here, from an IMP the guest asks for to a turned window's frame.
    // An IMP the guest asks for is one it means to branch to itself, with the
    // guest's own registers -- cocos2d's Timer caches -[target update:] when
    // the timer is scheduled and calls it every frame instead of sending the
    // message. A native IMP is a host address, and truncating it to a guest
    // word leaves a pc nothing put an instruction behind: such a guest's second
    // frame ended in "no IR at pc 0x86f8e00" and every frame after it did the
    // same. The guest's own function is the answer whenever the method is one
    // the guest wrote; a framework's IMP is not callable from guest code at
    // any width, so that one is left to the marshaller as before.
    //
    // Unless the guest answers the question itself. FoundationExtension --
    // under UI7Kit -- gives NSObject a +methodForSelector: of its own that
    // hands back a method *object*, and sends that -implementation; the IMP
    // this answered went out as the receiver, "guest bytes rather than an
    // object", and the launch stopped there.
    bool guest_answers_itself = false;
    if (!stret && (cs.flags & CachedSel::kSpecialCase) &&
        (strcmp(sel_name, "methodForSelector:") == 0 ||
         strcmp(sel_name, "instanceMethodForSelector:") == 0)) {
        for (Class c = cls; c && !guest_answers_itself; c = class_getSuperclass(c)) {
            guest_answers_itself = guest_imps_.count({(const void*)c, (const void*)sel}) != 0;
        }
    }
    if (!stret && !guest_answers_itself && (cs.flags & CachedSel::kSpecialCase) &&
        (strcmp(sel_name, "methodForSelector:") == 0 ||
                   strcmp(sel_name, "instanceMethodForSelector:") == 0)) {
        std::string want = guestString(cpu.r[2]);
        SEL asked = want.empty() ? nullptr : sel_registerName(want.c_str());
        // -instanceMethodForSelector: asks about instances of the receiver, so
        // its chain starts at the class itself rather than at the metaclass
        // `cls` is when a class is the one being messaged.
        Class from = strcmp(sel_name, "instanceMethodForSelector:") == 0 &&
                             object_isClass(receiver)
                         ? (Class)receiver
                         : cls;
        for (Class c = asked ? from : nil; c; c = class_getSuperclass(c)) {
            auto it = guest_imps_.find({(const void*)c, (const void*)asked});
            if (it == guest_imps_.end()) continue;
            returnToGuest(interpreter, it->second);
            result.handled = true;
            return result;
        }
        // A framework's method, then -- and the IMP the guest is owed is
        // still an address it will branch to with (self, _cmd, ...) in its
        // registers. That layout is objc_msgSend's own, so the send trap *is*
        // the IMP: branching to it re-enters this bridge, which looks the
        // selector up again and marshals the call whole, whatever the
        // signature. The host's real IMP truncated to a guest word was a pc
        // with nothing behind it -- Branch's SDK reads +[ASIdentifierManager
        // sharedManager] this way rather than linking AdSupport. The runtime
        // itself never answers nil here (an unknown selector gets
        // _objc_msgForward), so neither does this.
        //
        // Except that the send trap starts its lookup at the receiver's class,
        // and the IMP asked for is the one `from` has -- which a subclass may
        // have overridden. A proxy that overrides
        // -performSelector:withObject:afterDelay:inModes: and calls NSObject's
        // own through [NSObject instanceMethodForSelector:_cmd] had the send
        // trap find the override again, and the stack ran out. So a trap of the
        // class's own instead, which is a super send starting there: see
        // "_ios32_imp_from$".
        // Not for a struct return, whose IMP the guest calls with the buffer
        // in r0 and which the plain trap answers as it always has.
        if (asked && from) {
            Method m = class_getInstanceMethod(from, asked);
            const char* types = m ? method_getTypeEncoding(m) : nullptr;
            while (types && strchr("rnNoORV", *types)) ++types;
            if (types && *types != '{') {
                std::string pinned = std::string("_ios32_imp_from$") +
                                     (class_isMetaClass(from) ? "+" : "") +
                                     class_getName(from);
                if (uint32_t trap = loader_.trapForSymbol(pinned)) {
                    noteImpAsked(trap, from, asked);
                    returnToGuest(interpreter, trap);
                    result.handled = true;
                    return result;
                }
            }
        }
        if (asked) {
            if (uint32_t trap = loader_.trapForSymbol("_objc_msgSend")) {
                noteImpAsked(trap, from, asked);
                returnToGuest(interpreter, trap);
                result.handled = true;
                return result;
            }
        }
    }
    // A guest method reached from guest code needs no marshalling at all: the
    // arguments are already in the guest's layout, in the guest's registers,
    // and objc_msgSend_stret's hidden return pointer is in r0 on both sides.
    // Branching straight to it is what objc_msgSend itself does -- and it is
    // what makes struct arguments and struct returns work, because nothing is
    // converted. `dealloc` and `allocWithZone:` are excluded: those two are
    // installed natively on synthesised classes and must keep winning.
    //
    // And so is every send to an object being observed. -addObserver:forKeyPath:
    // makes a subclass of the object's class, overrides the setter for that key
    // in it, and points the object's isa at that class: the notification is not
    // in the setter, it is in the class standing above it. Branching straight to
    // the guest's own implementation walks past that class, so the setter runs,
    // the value changes, and nothing is ever told.
    //
    // A guest can be the whole of that: plain synthesised setters on its model,
    // and a view controller whose -observeValueForKeyPath: reacting to them is
    // all that draws. Every button reaches the guest, every setter runs, and
    // the screen never changes once.
    //
    // Named rather than inferred: NSKVONotifying_%s is what the runtime builds,
    // and it is the one thing this side can ask about a class without sending it
    // anything. The send then goes the ordinary way, so libobjc enters the
    // override, which says -willChangeValueForKey:, calls the implementation it
    // displaced -- the trampoline into this same guest method -- and says
    // -didChangeValueForKey: after it.
    const char* cls_name = cls ? class_getName(cls) : nullptr;
    const bool observed =
        cls_name && strncmp(cls_name, "NSKVONotifying_", 15) == 0;
    if (observed) {
        static std::set<std::string> said;
        if (said.size() < 8 && said.insert(cls_name).second) {
            NSLog(@"ios32: %s is being observed; its sends go the long way so "
                  @"the observer is told",
                  cls_name + 15);
        }
    }
    // Only the sends the observer's class answers itself, though: the setters
    // of the keys observed, and -class, -dealloc and _isKVOA. Every other
    // selector it inherits from the guest's class, and the long way ends in the
    // same guest method by way of a trampoline -- converting each argument to
    // this side's layout and back, which a struct argument does through
    // NSInvocation. And NSInvocation cannot take a struct with a union in it:
    // -setArgument:atIndex: traps. A guest that observes one of its controllers
    // and sends it a struct whose strings are each a union of a char* and a
    // pointer takes the launcher down with that send. Asked of the class's own
    // list, not of the runtime's lookup, which would ask a resolver about a
    // selector nothing has, and the list grows as more keys are observed, so it
    // is not kept.
    bool observer_answers = false;
    if (observed && !stret) {
        unsigned count = 0;
        if (Method* own = class_copyMethodList(cls, &count)) {
            for (unsigned i = 0; i < count && !observer_answers; ++i) {
                observer_answers = method_getName(own[i]) == sel;
            }
            free(own);
        }
    }
    // Except a struct-returning send, which is never one the observer's class
    // overrides -- it overrides setters, and a setter returns nothing -- and
    // which the long way gets wrong. The trampoline reads the size from the
    // encoding, and a four-byte struct comes back in r0 under the rule for
    // plain structs. A C++ type with a constructor of its own is returned
    // through the caller's buffer at any size, and that is the one place the
    // guest says so: it sent objc_msgSend_stret. A method that returns a
    // four-byte smart pointer, entered with self in r0, writes the pointer over
    // its own isa.
    if ((!observed || stret || !observer_answers) &&
        !(cs.flags & (CachedSel::kDealloc | CachedSel::kAllocWithZone))) {
        // What the guest's own runtime would have found, before what this
        // side registered. A class made from a Swift image does not always
        // give up its method list to addGuestMethods -- the layout past the
        // ObjC prefix is Swift's -- and the send then reached the framework
        // class underneath: NSArray answered -objectAtIndex: for
        // _SwiftDeferredNSArray by raising "method only defined for abstract
        // class", which is exactly right and exactly not what the guest
        // meant. Its method lists are still where a 32-bit runtime would look.
        //
        // Only where this side registered nothing for the selector anywhere up
        // the receiver's classes, though, and that is asked first. The lists
        // are read out of guest memory a name at a time, each a string copied
        // out and compared, and their answer was never taken where the
        // selector is known: every send a guest made to one of its own class
        // methods read the metaclass's list as far as the method and threw
        // the address away for the same one out of guest_imps_.
        //
        // Nor where an exchange gave the method a framework's body:
        // the lists walked here are the image's and still name the
        // guest's own function. A guest swaps +[NSBundle
        // bundleWithPath:] with a shim's method of the same name, whose
        // body sends the shim's selector meaning the original -- and
        // the walk answered with the shim again, until the stack ran
        // out.
        //
        // And the classes are asked only about a selector that has ever been
        // a guest method's or a withdrawn one's on any class at all
        // (guest_imp_sels_). A send to a framework's object is nearly always
        // of a selector that has not -- -count, -objectAtIndex:, -length --
        // and it asked both maps at every class up the receiver's chain, two
        // tree searches a class, to be told no at each.
        Class known_at = nil;
        if (guest_imp_sels_.count((const void*)sel) != 0) {
            for (Class c = cls; c && !known_at; c = class_getSuperclass(c)) {
                g_guest_imp_classes_asked.fetch_add(1, std::memory_order_relaxed);
                const std::pair<const void*, const void*> k{(const void*)c, (const void*)sel};
                if (guest_imps_.count(k) != 0 || guest_imps_withdrawn_.count(k) != 0) known_at = c;
            }
        }
        if (!known_at && !super && !isHandle(recv_handle) && !Loader::isTrap(recv_handle) &&
            memory_.isMapped(recv_handle)) {
            std::string walked;
            if (uint32_t imp = guestImpByWalking(recv_handle, sel_name, &walked)) {
                ++messages_;
                cpu.pc() = imp & ~1u;
                result.handled = true;
                return result;
            }
        }
        // And what this side registered, from the first class up the chain
        // that has an entry: none below it has one for the loop to find, and
        // a selector that is not known has none at all.
        for (Class c = known_at; c; c = class_getSuperclass(c)) {
            // A class whose method an exchange gave a framework body defines
            // it there, natively, and nothing above it is reached: the
            // runtime's lookup stops at the first class that has the method,
            // and so does this one. NSBundleShim is NSBundle's subclass, and
            // past its own withdrawn entry the walk found NSBundle's -- which
            // the exchange had made the shim.
            //
            // By the name that has the framework's types, where the guest
            // declared its own in other widths; see nameTheBody.
            if (guest_imps_withdrawn_.count({(const void*)c, (const void*)sel})) {
                const auto body = exchanged_bodies_.find({(const void*)c, (const void*)sel});
                if (body != exchanged_bodies_.end()) {
                    sel = sel_registerName(body->second.c_str());
                    sel_name = sel_getName(sel);
                }
                break;
            }
            auto it = guest_imps_.find({(const void*)c, (const void*)sel});
            if (it == guest_imps_.end()) continue;
            // Except an implementation that is the forwarder, which a hooking
            // library installs on purpose to send a method through
            // -forwardInvocation:. Branched to, it would be answered as an
            // ordinary send of the same selector, which starts the lookup
            // again from the receiver's own class: Aspects made
            // -[UIViewController viewDidLoad] _objc_msgForward, and a
            // subclass's [super viewDidLoad] came back into its own
            // -viewDidLoad until the stack ran out. The send goes the long way
            // instead, to the trampoline that forwards; see trampolineCall.
            if (isForwardTrap(it->second)) break;
            // Nor a method a class nearer the receiver defines itself. The
            // runtime's lookup stops at the first class whose own list has the
            // selector, and a framework class between the receiver and the
            // guest's category is such a class far more often than not: a guest
            // adds -[NSObject initWithCoder:], which reads every property back
            // out of the archive, and UIViewSingleViewControllerHost's [super
            // initWithCoder:] reached it instead of UIView's. The category set
            // nil for an int property, KVC raised, and the nib was left with a
            // view that never finished -initWithCoder:.
            //
            // Asked only here, where a guest method has been found above the
            // class the walk started at, and only of the framework classes in
            // between: a synthesised class defines natively nothing the guest
            // wrote that is not in guest_imps_ already.
            if (c != cls &&
                nearerClassDefines((const void*)cls, (const void*)c, (const void*)sel)) {
                break;
            }
            // An instance of one of these classes has a guest address unless it
            // was made by a session that has ended, whose window this one
            // cannot name -- and a token is not something the method could
            // dereference as self. A class receiver is a token legitimately,
            // which is what tells the two apart. So is every instance of a
            // class the host owns and a guest category merely wrote on: a
            // UIView is UIKit's own object wherever the method came from, and
            // the guest's own method knows to reach it through the bridge.
            //
            // Nor a managed object, which Core Data makes itself: a fetched
            // object is an instance of the dynamic subclass Core Data derives
            // from the entity's class (Entity_Entity_ under the guest's
            // Entity), allocated on the host for the context of the session
            // that is running. mogenerator's machine classes write accessors
            // over it that only send -- an -objectID that is `return [super
            // objectID]` -- and MagicalRecord was handed nil for every object
            // ID it asked for.
            static Class managed_object = objc_getClass("NSManagedObject");
            if (isHandle(recv_handle) && !class_isMetaClass(c) &&
                !category_hosts_.count((const void*)c) &&
                !(managed_object &&
                  classDescendsFrom((const void*)cls, managed_object))) {
                // On a budget, like the same refusal in the trampoline. A
                // framework does not stop asking because a session ended --
                // UIKit keeps sending to a table view whose guest is gone --
                // so this is a send per frame for as long as the view is on
                // screen, and the flood arrives exactly while the next app is
                // launching.
                static uint64_t stale = 0;
                if (++stale <= 20) {
                    NSLog(@"ios32: -[%s %s] belongs to a finished session; "
                          @"declined",
                          class_getName(c), sel_name);
                }
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
            ++messages_;
            // IOS32_SELWATCH=name[,name...]: say every one of the guest's own
            // methods whose selector is listed, as it is entered, with the
            // class it was found on and the first three argument registers.
            //
            // The trace of native -> guest calls says nothing about a send the
            // guest makes to itself, and a guest's own state machine is made of
            // those. The case it was written for is a key handler: three
            // methods record a touch, a fourth turns the record into edges once
            // a frame -- pressed = ~was & is -- and the guest reads the edge
            // once a frame. An edge lasts one frame, so there are several ways
            // to lose one, and which one a run lost can only be read off the
            // order the calls came in.
            //
            // The registers as both floats and words, because the encoding is
            // not consulted here and a CGPoint in r2:r3 with an index behind it
            // is as likely as three words.
            static const std::set<std::string>& kSelWatch = watchedSends();
            if (!kSelWatch.empty() && kSelWatch.count(sel_name)) {
                float f2, f3;
                memcpy(&f2, &cpu.r[2], 4);
                memcpy(&f3, &cpu.r[3], 4);
                // And who sent it: a value that is wrong on arrival was
                // wrong in the caller, and the caller is the next question.
                NSLog(@"ios32: sel: [%s %s] r1 %#x r2 %#x/%g r3 %#x/%g sp0 %#x from %#x",
                      class_getName(c), sel_name, cpu.r[1], cpu.r[2], f2,
                      cpu.r[3], f3, memory_.read<uint32_t>(cpu.sp()), cpu.lr());
            }
            // A super send arrives with r0 pointing at the objc_super struct,
            // not at the receiver. The guest method expects self.
            //
            // Unless the implementation is a block, which is entered the way
            // libobjc enters one: the literal takes the place of self, self
            // moves along one register to where the block's own first declared
            // parameter is, and _cmd is not passed at all -- a block has
            // nowhere to put it. Everything after that lines up without
            // moving, and the same two registers are the right ones for a
            // struct return, where recv_reg is already one along.
            //
            // Without this the block's invoke was handed a class where its
            // captures should be and read its own state out of a class_t.
            // Realm installs every model class's +className through
            // imp_implementationWithBlock. The trampoline path has always got
            // this right, so which of the two a send took decided whether the
            // app lived.
            auto blk = guest_imp_blocks_.find({(const void*)c, (const void*)sel});
            if (blk != guest_imp_blocks_.end() && blk->second) {
                cpu.r[recv_reg] = blk->second;
                cpu.r[recv_reg + 1] = recv_handle;
            } else {
                cpu.r[recv_reg] = recv_handle;
            }
            cpu.pc() = it->second & ~1u;
            result.handled = true;
            return result;
        }
    }

    // Past every guest implementation, so this is a message about to be
    // answered by a framework -- which is the first moment it matters whether
    // the guest ever handed its host half to an initialiser.
    hostInitIfRaw(receiver, (const void*)cls, sel_name);

    // -doesNotRecognizeSelector: sent by the guest and answered by NSObject's:
    // [super doesNotRecognizeSelector:sel] out of a guest's own override (see
    // the unknown selector below, which calls that override), or [self
    // doesNotRecognizeSelector:_cmd] in an abstract method's body. A device's
    // raises NSInvalidArgumentException. The host's names the host's class and
    // address, and on the phone it is replaced by one that logs and returns
    // where a return is survived (see the NSArray arm in bind_classes), so the
    // raise is made here with the device's reason and offered to the guest's
    // @catch, as the unknown selector's is. Not taken, the send goes on to the
    // host as it always did.
    if ((cs.more & CachedSel::kLateCase) && !stret &&
        !strcmp(sel_name, "doesNotRecognizeSelector:")) {
        const std::string missing = guestString(cpu.r[2]);
        std::string why;
        if (!missing.empty() &&
            raiseGuestNSException(interpreter, "NSInvalidArgumentException",
                                  unrecognizedSelectorReason(receiver, recv_handle,
                                                             missing.c_str()),
                                  &why)) {
            NSLog(@"ios32: -doesNotRecognizeSelector: %s raised as "
                  @"NSInvalidArgumentException, which the guest's @catch took",
                  missing.c_str());
            result.handled = true;
            return result;
        }
        if (!why.empty()) {
            result.error = why;
            return result;
        }
    }

#if TARGET_OS_IPHONE
    // A send to the general pasteboard that reads what is on it, which since
    // iOS 16 the system asks the person about when another app put it there,
    // or that writes the guest's own: told before it goes on to UIKit, so
    // that the resign the paste prompt makes is the guest's iOS's to keep
    // from it. Only UIKit's general pasteboard; asked of it only for the
    // names pasteboardSend lists. See noteGuestPasteboardSend.
    if ((cs.more & CachedSel::kPasteboardSend) && !super && !stret && receiver &&
        classDescendsFrom((const void*)cls, [UIPasteboard class]) &&
        receiver == (id)[UIPasteboard generalPasteboard]) {
        noteGuestPasteboardSend((void*)receiver, cs.name);
    }
#endif

    // -[NSString integerValue] and -[NSScanner scanInteger:] as a 32-bit
    // Foundation answered them, where NSInteger is an int: they were
    // -intValue and -scanInt:, which stop at INT_MAX and INT_MIN. Sent as
    // they are here, the 64-bit answer was cut to four bytes: "2147483648"
    // read as -2147483648 where an iPhone 5 on iOS 9 said 2147483647, and
    // "9223372036854775808" as -1 (tools/devprobe, cases/libc_numbers.m). A
    // host string or scanner only; a guest class that answers either for
    // itself has been sent it above, and -[NSNumber integerValue], which cut
    // where these stop, is not touched.
    if ((cs.more & CachedSel::kGuestNSInteger) && !super && !isSynthesisedClass(cls)) {
        if (strcmp(sel_name, "integerValue") == 0 && classDescendsFrom(cls, [NSString class])) {
            sel = @selector(intValue);
            sel_name = "intValue";
        } else if (strcmp(sel_name, "scanInteger:") == 0 && classDescendsFrom(cls, [NSScanner class])) {
            sel = @selector(scanInt:);
            sel_name = "scanInt:";
        }
    }
    Method m = class_getInstanceMethod(cls, sel);
    const char* enc = m ? method_getTypeEncoding(m) : nullptr;
    // A class with no method for the selector is not necessarily the wrong
    // receiver: a proxy answers -methodSignatureForSelector: and forwards
    // whatever arrives. UIKit's appearance proxy is one, and it stands between
    // the guest and every -[UINavigationBar appearance] setter it makes --
    // where refusing the message ended the caller, which for a Unity guest
    // can be -startUnity:, two statements after it armed the display link.
    //
    // The signature is asked for the encoding it already knows, rather than
    // assumed: the proxy answers with the real method's, argument types and
    // all, which is exactly what the call below has to marshal.
    std::string forwarded;
    if (!enc && class_getInstanceMethod(cls, @selector(methodSignatureForSelector:))) {
        NSMethodSignature* sig = [receiver methodSignatureForSelector:sel];
        if (sig) {
            forwarded = [sig methodReturnType];
            for (NSUInteger i = 0; i < sig.numberOfArguments; ++i)
                forwarded += [sig getArgumentTypeAtIndex:i];
            enc = forwarded.c_str();
        }
    }
    if (!enc) {
        // The guest's own answer, before giving up. An object whose class
        // could not be made carries a stand-in this side chose, and that
        // stand-in knows nothing -- but the guest's class_t is still in guest
        // memory with its method lists where a 32-bit runtime would look.
        if (uint32_t g = swiftObjectOf(receiver)) {
            std::string walked_types;
            if (uint32_t imp = guestImpByWalking(g, sel_name, &walked_types)) {
                if (!walked_types.empty()) {
                    forwarded = walked_types;
                    enc = forwarded.c_str();
                }
            }
        }
    }
    // Dynamic method resolution, which libobjc does before it forwards: the
    // class is asked +resolveInstanceMethod: -- +resolveClassMethod: for a
    // class method -- and a YES means a method was added and the lookup is
    // made again. Only a resolver of the guest's own, entered as the guest's:
    // a framework's never had anything to add for a guest selector, and a
    // category's resolver on a framework class is deliberately not attached to
    // the host (see the registration). MagicalRecord's shorthand is exactly
    // that resolver, swizzled onto NSManagedObject: +findAll on a model class
    // is resolved by it to +MR_findAll, and is an unknown selector without it.
    if (!enc && !super) {
        static SEL resolve_class = @selector(resolveClassMethod:);
        static SEL resolve_inst = @selector(resolveInstanceMethod:);
        const bool on_class = class_isMetaClass(object_getClass(receiver));
        const SEL resolver = on_class ? resolve_class : resolve_inst;
        Class owner = on_class ? (Class)receiver : object_getClass(receiver);
        uint32_t resolver_imp = 0;
        for (Class c = object_getClass(owner); c && !resolver_imp; c = class_getSuperclass(c)) {
            auto it = guest_imps_.find({(const void*)c, (const void*)resolver});
            if (it != guest_imps_.end()) resolver_imp = it->second;
        }
        // Bounded, because a resolver that answers YES without adding
        // anything would otherwise be asked for ever.
        static thread_local int resolving = 0;
        if (resolver_imp && resolving < 2) {
            uint64_t yes = 0;
            std::string why;
            ++resolving;
            const bool ran = callGuestPointer(
                resolver_imp,
                {handleFor((void*)owner), guestSelector(sel_getName(resolver)), guestSelector(sel_name)},
                {}, &yes, &why);
            BridgeResult again;
            const bool retry = ran && (yes & 0xFF);
            if (retry) again = msgSendBody(interpreter, false, stret, false, cs);
            --resolving;
            if (retry) return again;
        }
    }
    // And a guest that forwards. The runtime asks -forwardingTargetForSelector:
    // before it gives up, and a guest that implements it means what it answers:
    // a library may give its settings class a +forwardingTargetForSelector:
    // that hands every class-level setter to the shared instance, and without
    // this such a send ends the launch as an unknown selector. Only the guest's
    // own -- a framework's goes through the method signature above -- and only
    // to somewhere else, so that the second send is never the first again.
    if (!enc && !super) {
        static SEL forward_sel = @selector(forwardingTargetForSelector:);
        bool guest_forwards = false;
        for (Class c = object_getClass(receiver); c && !guest_forwards; c = class_getSuperclass(c))
            guest_forwards = guest_imps_.count({(const void*)c, (const void*)forward_sel}) != 0;
        if (guest_forwards) {
            // Bounded, for a pair of objects that forward to each other.
            static thread_local int forwarding = 0;
            id target = forwarding < 4
                            ? ((id (*)(id, SEL, SEL))objc_msgSend)(receiver, forward_sel, sel)
                            : nil;
            if (target && target != receiver && messageable(target)) {
                cpu.r[recv_reg] = handleFor((void*)target);
                ++forwarding;
                BridgeResult again = msgSendBody(interpreter, false, stret, false, cs);
                --forwarding;
                return again;
            }
        }
    }
    if (!enc) {
        // "+[" for a class's own method: `cls` is the metaclass then, and a
        // line that reads -[UIImage name:] sends whoever reads it looking for
        // an instance that was never there.
        result.error = std::string("unknown selector ") +
                       (class_isMetaClass(cls) ? "+[" : "-[") + class_getName(cls) +
                       " " + sel_name + "]";
        // Whether the guest itself gave a class in the chain this method. A
        // category the guest put on a framework class is installed there as a
        // trampoline, so finding it here and not on the host says the
        // installation is what failed, not the guest's expectation.
        bool gave = false;
        for (Class c = cls; c; c = class_getSuperclass(c)) {
            if (!guest_imps_.count({(const void*)c, (const void*)sel})) continue;
            Method on = class_getInstanceMethod(c, sel);
            NSLog(@"ios32: ...the guest gave %s this method; the host's %s has %s",
                  class_getName(c), class_getName(c),
                  on ? "one" : "none");
            gave = true;
            break;
        }
        static const char* catwatch = getenv("IOS32_CATWATCH");
        if (!gave && catwatch) {
            std::string chain;
            for (Class c = cls; c; c = class_getSuperclass(c)) {
                char part[96];
                snprintf(part, sizeof part, " %s(%p)", class_getName(c), (void*)c);
                chain += part;
            }
            size_t named = 0;
            for (const auto& [k, v] : guest_imps_)
                if (k.second == (const void*)sel) ++named;
            NSLog(@"ios32: ...chain%s; sel %p; %zu guest entries name it; receiver %#x -> "
                  @"%p (a class: %d, its isa %p)",
                  chain.c_str(), (void*)sel, named, recv_handle, (void*)receiver,
                  (int)object_isClass(receiver), (void*)object_getClass(receiver));
        }
        // What a device does last, once nothing above has answered: it sends
        // the receiver -doesNotRecognizeSelector:, and NSObject's raises
        // NSInvalidArgumentException. What the runtime asks before that has
        // been asked above -- a method signature and -forwardInvocation:,
        // which is how a framework's proxy answers, the guest's resolver and
        // its -forwardingTargetForSelector: -- and this is the step after.
        //
        // The guest's own -doesNotRecognizeSelector: first, where its class
        // chain has one: on a device that is what is called, and it is the
        // guest's to raise from -- by itself or through [super
        // doesNotRecognizeSelector:], which the arm for that selector raises
        // below. Entered as the guest's and waited for. A raise out of it
        // towards a @catch out here waits for this send to return and lands
        // as it does. One that returns is the end of the app on a device: the
        // forwarding has nothing to go on with, so the send is refused as it
        // always was.
        uint32_t own_refusal = 0;
        {
            static SEL refuse = @selector(doesNotRecognizeSelector:);
            for (Class c = object_getClass(receiver); c && !own_refusal; c = class_getSuperclass(c)) {
                auto it = guest_imps_.find({(const void*)c, (const void*)refuse});
                if (it != guest_imps_.end()) own_refusal = it->second;
            }
        }
        static thread_local int refusing = 0;
        if (own_refusal && refusing < 2) {
            uint64_t ignored = 0;
            std::string why;
            ++refusing;
            const bool returned = callGuestPointer(
                own_refusal,
                {recv_handle, guestSelector("doesNotRecognizeSelector:"), guestSelector(sel_name)},
                {}, &ignored, &why);
            --refusing;
            // A run stopped by a raise on its way out here reads as one that
            // returned; the waiting exception is what tells them apart.
            if (libc_.hasPendingUnwind()) {
                NSLog(@"ios32: %s; the guest's own -doesNotRecognizeSelector: raised, "
                      @"towards its @catch",
                      result.error.c_str());
                ++messages_;
                returnToGuest(interpreter, 0);
                result.error.clear();
                result.handled = true;
                return result;
            }
            NSLog(@"ios32: %s; the guest's own -doesNotRecognizeSelector: %s",
                  result.error.c_str(),
                  returned ? "returned, which a device does not survive" : why.c_str());
            if (!returned && !why.empty()) result.error = why;
            return result;
        }
        // NSObject's, then, offered to the guest's @catch the way a raise out
        // of a framework is (see hostSendRaised): a guest of this era uses
        // @catch as control flow, and sends without a test inside @try. A
        // 2010 game engine sends -needsRendering to the first view in its
        // window inside its render thread's @try; on a device the raise
        // ends that loop through the guest's own @catch, which logs it and
        // marks the thread stopped so that it can be started again. Ending the
        // guest call instead left the thread marked running for good.
        //
        // Offered, not forced: when no frame of the guest's catches it, the
        // send is refused exactly as it always was. Said either way, because
        // a catch swallows what a crawl would otherwise have seen -- a method
        // a stand-in lacks lands here as readily as a guest's mistake.
        {
            std::string why;
            if (raiseGuestNSException(interpreter, "NSInvalidArgumentException",
                                      unrecognizedSelectorReason(receiver, recv_handle, sel_name),
                                      &why)) {
                NSLog(@"ios32: %s; raised as NSInvalidArgumentException, offered to the "
                      @"guest's @catch, which took it",
                      result.error.c_str());
                result.error.clear();
                result.handled = true;
                return result;
            }
            if (!why.empty()) {
                NSLog(@"ios32: %s; raised as NSInvalidArgumentException: %s",
                      result.error.c_str(), why.c_str());
                result.error = why;
                return result;
            }
        }
        NSLog(@"ios32: %s", result.error.c_str());
        return result;
    }

    // Tracing the guest -> native direction is the only way to see what the
    // app is actually asking the frameworks to do. Capped so a frame loop does
    // not bury the interesting part.
    // With the guest's return address, because a selector on its own does not
    // say who asked. The one thing a message trace is wanted for is placing a
    // moment in the guest's own code -- which branch it took, what it was
    // about to do next -- and lr is that address.
    if (trace_out_ < traceLimit()) {
        ++trace_out_;
        NSLog(@"ios32:    [%s %s] from %#x",
              class_getName(object_getClass(receiver)), sel_name, cpu.lr());
    }
#if TARGET_OS_IPHONE
    // IOS32_TITLEWATCH: every title a guest sets, with the string in it, and
    // what the receiver's tab bar item said beforehand. A nav bar title and a
    // tab bar title are one property in UIKit and two on the screen, and which
    // of the two a guest was writing to is not a question the message trace
    // answers -- it prints the selector and the caller, and both spellings are
    // -setTitle:. The environment is read once: this is on every send.
    static const bool title_watch = getenv("IOS32_TITLEWATCH") != nullptr;
    // The receiver and the argument are the guest's, and the line asks neither
    // what kind it is: the class is walked, and only a framework's string is
    // written. The tab bar item is UIKit's own question of a controller, one
    // UIKit asks of every controller it shows, and its title too is written
    // only where it is a framework's string. See framework_object.h.
    if (title_watch && strstr(sel_name, "itle")) {
        id arg = (id)objectFor(cpu.r[2]);
        NSString* tab = nil;
        if (classDescendsFrom(object_getClass((id)receiver), [UIViewController class]))
            tab = ((UIViewController*)receiver).tabBarItem.title;
        NSLog(@"ios32: title: [%s %s %@] from %#x, tab was %@",
              class_getName(object_getClass(receiver)), sel_name,
              messageable(arg) && ios32::frameworkStringToWrite(arg) ? arg : (id)@"-",
              cpu.lr(), ios32::forTheLog(tab, NSString.class));
    }
#endif

    // What the guest asked the network for, and what came back -- outside the
    // trace budget, because a download is the last thing a launch does and the
    // budget is spent by the time it gets there. Twice now the question "did
    // the request happen, and what did it answer" has cost a device round trip
    // for want of these two lines: a request that App Transport Security
    // refused looks exactly like a server that is gone, and the selector on
    // its own distinguishes neither.
    //
    // The request, the response and the error are the guest's arguments and
    // receivers, and each is asked only through methods that are the
    // framework's: all three are concrete classes whose answers here are their
    // own storage, so a class of the guest's below one is asked too, unless it
    // answers one of the questions itself (frameworkMethodsOfKind). What they
    // hand back -- strings, a URL, the user info -- is asked only where it is
    // a framework's object, and anything refused is named by its class. These
    // lines are no question of the guest's. See framework_object.h.
    if ((cs.more & CachedSel::kLateCase) && net_said_ < 40) {
        auto say = [&](NSString* what) {
            ++net_said_;
            NSLog(@"ios32: net: %@", what);
        };
        auto where = [](NSURL* url) -> id {
            return ios32::frameworkObjectToAsk(url, [NSURL class], {@selector(absoluteString)})
                       ? ios32::forTheLog(url.absoluteString, NSString.class)
                       : ios32::forTheLog(url, [NSURL class]);
        };
        // And the forms with startImmediately: and with a completion handler,
        // which SDK network layers of the iOS 5 era used: a guest that
        // died on a reply from a server that answers differently today left
        // no line naming what it had asked for.
        if (strcmp(sel_name, "connectionWithRequest:delegate:") == 0 ||
            strcmp(sel_name, "initWithRequest:delegate:") == 0 ||
            strcmp(sel_name, "initWithRequest:delegate:startImmediately:") == 0 ||
            strcmp(sel_name, "sendAsynchronousRequest:queue:completionHandler:") == 0 ||
            strcmp(sel_name, "sendSynchronousRequest:returningResponse:error:") == 0) {
            id req = (id)objectFor(cpu.r[2]);
            if (ios32::frameworkMethodsOfKind(req, objc_getClass("NSURLRequest"),
                                              {@selector(valueForHTTPHeaderField:),
                                               @selector(HTTPMethod), @selector(URL)})) {
                // With the User-Agent, because a server may answer a request
                // by who it thinks is asking and this host is not the app.
                // A server can answer 301 to its own URL -- forever --
                // for any agent with "CFNetwork" in it, and 200 for everything
                // else; so which agent went out is the difference between a
                // live server and a dead one.
                id agent = ios32::forTheLog([req valueForHTTPHeaderField:@"User-Agent"],
                                            NSString.class)
                               ?: @"(the host's own)";
                say([NSString stringWithFormat:@"%@ %@ as %@",
                                               ios32::forTheLog([req HTTPMethod],
                                                                NSString.class) ?: @"GET",
                                               where([req URL]), agent]);
            } else if (req && messageable(req)) {
                say([NSString stringWithFormat:@"a %s for a request, not asked what it asks",
                                               object_getClassName(req)]);
            }
        } else if (strcmp(sel_name, "statusCode") == 0 &&
                   classDescendsFrom(nativeClassOf(receiver), objc_getClass("NSHTTPURLResponse"))) {
            if (ios32::frameworkMethodsOfKind((id)receiver, objc_getClass("NSHTTPURLResponse"),
                                              {@selector(statusCode), @selector(URL)})) {
                say([NSString stringWithFormat:@"%ld %@",
                              (long)[(NSHTTPURLResponse*)receiver statusCode],
                              where([(NSHTTPURLResponse*)receiver URL])]);
            } else {
                say([NSString stringWithFormat:@"a %s was asked its status",
                                               object_getClassName((id)receiver)]);
            }
        } else if ((strcmp(sel_name, "localizedDescription") == 0 ||
                    strcmp(sel_name, "code") == 0) &&
                   classDescendsFrom(nativeClassOf(receiver), objc_getClass("NSError"))) {
            // The description alone is the sentence iOS shows a person; the
            // domain and code are what name the cause. ATS refusal and a dead
            // host read almost the same in the first and not at all in the
            // second. The description is the one the error carries under
            // NSLocalizedDescriptionKey, as the trampoline's `net: failed`
            // line reads it, and not -localizedDescription, which for an
            // error without the key asks the domain's user-info provider --
            // and that may be a block of the guest's.
            NSError* e = (NSError*)receiver;
            if (ios32::frameworkMethodsOfKind(e, [NSError class],
                                              {@selector(domain), @selector(code),
                                               @selector(userInfo)})) {
                NSDictionary* info = e.userInfo;
                id said = ios32::frameworkObjectToAsk(info, [NSDictionary class],
                                                      {@selector(objectForKey:)})
                              ? [info objectForKey:NSLocalizedDescriptionKey]
                              : nil;
                say([NSString stringWithFormat:@"%@ %ld: %@",
                                               ios32::forTheLog(e.domain, NSString.class),
                                               (long)e.code,
                                               ios32::forTheLog(said, NSString.class)
                                                   ?: @"no description"]);
            } else {
                say([NSString stringWithFormat:@"a %s was asked -%s", object_getClassName(e),
                                               sel_name]);
            }
        }
    }
    // The other way an app of this age plays a song, and the one the sample
    // counters are blind to. AVAudioPlayer and AVPlayer decode and mix inside
    // the frameworks: nothing they produce passes through the render queue, so
    // an app whose whole soundtrack is a file and a -play reads out of those
    // counters as unbroken silence however loud it actually is. Counting the
    // starts here is what lets the heartbeat tell an app that is quiet from one
    // that is merely playing somewhere the queue cannot see.
    // And a crawl's silence for both of them, which mix where nothing of this
    // side's can zero their output: turned down before each -play, and the
    // guest's own volume and mute held there. See audio_mute.h.
    if ((cs.more & CachedSel::kLateCase) &&
        (strcmp(sel_name, "setVolume:") == 0 || strcmp(sel_name, "setMuted:") == 0) &&
        guestAudioMuted() &&
        (classDescendsFrom(nativeClassOf(receiver), objc_getClass("AVAudioPlayer")) ||
         classDescendsFrom(nativeClassOf(receiver), objc_getClass("AVPlayer")))) {
        cpu.r[2] = sel_name[3] == 'M' ? 1u : 0u;  // YES for setMuted:, 0.0f for setVolume:
    }
    // Every spelling of a start, not -play alone: AVAudioPlayer's
    // -playAtTime: (iOS 4) and AVPlayer's -setRate: to anything but zero and
    // -playImmediatelyAtRate: start as surely, and a player started by one of
    // them was neither muted for a crawl nor remembered for shutdown().
    // -setRate: is AVPlayer's start only; AVAudioPlayer's changes the speed.
    // The class is asked only once the selector is one of these: this is on
    // every send's way.
    const bool rate_start = (cs.more & CachedSel::kLateCase) &&
                            strcmp(sel_name, "setRate:") == 0 && (cpu.r[2] & 0x7fffffffu) != 0;
    const bool at_rate = (cs.more & CachedSel::kLateCase) &&
                         strcmp(sel_name, "playImmediatelyAtRate:") == 0;
    const bool any_start = rate_start || at_rate ||
                           ((cs.more & CachedSel::kLateCase) &&
                            (strcmp(sel_name, "play") == 0 || strcmp(sel_name, "playAtTime:") == 0));
    const bool is_av_player =
        any_start && classDescendsFrom(nativeClassOf(receiver), objc_getClass("AVPlayer"));
    const bool is_av_audio_player =
        any_start && !is_av_player && !rate_start && !at_rate &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("AVAudioPlayer"));
    if (is_av_player || is_av_audio_player) {
        if (guestAudioMuted()) {
            // By selector: AVFoundation's classes are not declared in every
            // build of this file. AVPlayer answers both and is muted;
            // AVAudioPlayer has only a volume.
            if ([(id)receiver respondsToSelector:@selector(setMuted:)])
                ((void (*)(id, SEL, BOOL))objc_msgSend)((id)receiver, @selector(setMuted:), YES);
            else if ([(id)receiver respondsToSelector:@selector(setVolume:)])
                ((void (*)(id, SEL, float))objc_msgSend)((id)receiver, @selector(setVolume:), 0.0f);
        }
        ++player_starts_;
        // The first few, with the guest's own return address, and outside the
        // trace budget for the reason the network lines are: sound starts long
        // after a launch has spent it, and "how often, and from where" is the
        // whole question when an app plays the same effect over and over.
        //
        // A guest whose game screen starts about ten -play a second and never
        // stops is what the person at the phone hears as a button being
        // hammered. A counter says how many; only the
        // call site says which of the guest's loops.
        // The first dozen, and then one in two hundred. An app that plays a
        // sound now and then is described by the first few; one that plays the
        // same effect ten times a second is described by the sample, and the
        // twelve would otherwise all be spent on the menu music before the
        // loop that matters has started.
        if (player_starts_ <= 12 || player_starts_ % 200 == 0) {
            // With the chain above it, because the send itself is always the
            // same one line of the app's sound manager -- what differs, and
            // what says which loop is doing this, is who called that.
            NSLog(@"ios32: audio: [%s play] #%llu from %#x%s",
                  nativeClassName(receiver),
                  (unsigned long long)player_starts_, cpu.lr() & ~1u,
                  guestCallChain(cpu.r[7]).c_str());
        }
        // And remembered, for the same reason a running output unit is: it
        // belongs to the frameworks rather than to the guest and outlives the
        // session that started it. Measured with a guest's title music --
        // the back button stopped the OpenAL side (`client stopping:
        // RemoteIOClient ... running count now 2`) and left the player's
        // `AudioQueueObject ... play` running, so starting the app again put
        // a second one beside it: `running count now 4`, two copies of the
        // same song. See shutdown().
        if (std::find(guest_players_.begin(), guest_players_.end(),
                      (void*)receiver) == guest_players_.end()) {
            guest_players_.push_back((void*)[receiver retain]);
        }
    }

    // Once the guest has attached its renderbuffer, its view exists and has
    // the size it asked for. With IOS32_SCREEN that is the old geometry, which
    // occupies a corner of a modern display -- so the picture is scaled up to
    // fill it. Doing it here rather than at launch means it happens exactly
    // when there is something to scale, however long the guest took to get
    // there.
#if TARGET_OS_IPHONE
    if (!super && (cs.flags & CachedSel::kRenderbufferStorage) && screenOverride()) {
        id drawable = (id)objectFor(cpu.r[3]);
        UIView* view = [drawable isKindOfClass:objc_getClass("CALayer")]
                           ? (UIView*)[(CALayer*)drawable delegate]
                           : nil;
        if ([view isKindOfClass:objc_getClass("UIView")]) {
            // Scale the window, not the drawing view. The guest sized its
            // UIWindow from the 320x480 bounds this same override reports, and
            // UIKit does not clip drawing to a view's bounds but it does clip
            // hit-testing to them -- so scaling anything inside the window
            // gives a picture that fills the display and a touchable area that
            // is still a 320x480 box in the top-left corner. The menu was fully
            // visible and everything below y=480 was dead to the touch.
            //
            // Which is why the window is asked for rather than walked to. An
            // EAGLView of this era builds its framebuffer from -layoutSubviews,
            // and by then the window is above it; Unity's DisplayConnection
            // makes the view, its layer and the renderbuffer in one breath and
            // only afterwards hands the view to a controller, so walking up the
            // superviews arrives back at the view itself. A transform left
            // there is worse than none: whoever installs the view later sets
            // its frame to the window's 320x480, and a frame assigned through a
            // scale is kept as bounds divided by it. Unity went on laying the
            // scene out for the 320x480 screen it had been told about while
            // drawing into the 261x391 that were left, and a fifth of it fell
            // off the right and bottom edges.
            UIWindow* window = view.window;
            if (!window && !guest_windows_.empty())
                window = (UIWindow*)guest_windows_.back();
            // A window that already carries a transform has been through here.
            // Asking the window itself is what makes a second guest in the same
            // host work: the flag this once was belonged to the process rather
            // than to the session, so every app after the first came up
            // unscaled in the corner.
            if (window && CGAffineTransformIsIdentity(window.transform)) {
                // The host's scene, which is the screen on a phone and the
                // narrower window a tablet in Split View gives it.
                double scene_w = 0, scene_h = 0;
                CGSize screen = hostSceneSize(&scene_w, &scene_h)
                                    ? CGSizeMake(scene_w, scene_h)
                                    : [UIScreen mainScreen].bounds.size;
                CGSize have = window.bounds.size;
                if (have.width > 0 && have.height > 0) {
                    // Uniform, so the guest's aspect ratio survives; the
                    // remainder is letterbox rather than distortion.
                    CGFloat k = MIN(screen.width / have.width,
                                    screen.height / have.height);
                    window.transform = CGAffineTransformMakeScale(k, k);
                    window.center = CGPointMake(screen.width / 2,
                                                screen.height / 2);
                    NSLog(@"ios32: scaled the guest's %gx%g %s by %g", have.width,
                          have.height, object_getClassName(window), k);
                }
            }
        }
    }
#endif

    // The system version the guest is told about. Code of this era asks for it
    // to decide what the system underneath can do, and the answer it gets here
    // is a number from a decade after it shipped: every "is this new enough"
    // test passes, and the guest then goes down a path written for a system
    // whose classes and behaviours are not the ones it is actually talking to.
    if (!super && !stret && (cs.flags & CachedSel::kSystemVersion) &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIDevice"))) {
        if (const char* v = systemVersionOverride()) {
            cpu.r[0] = handleFor([NSString stringWithUTF8String:v]);
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }

    // Which way up the guest thinks it is, asked from inside its own screen
    // capture and nowhere else.
    //
    // The app turns the picture it has just rendered by a quarter, because in
    // 2010 a landscape app was handed a portrait screen and drew its content
    // sideways into it. This launcher hands a landscape-only guest a landscape
    // screen, so the render is already upright and that turn is one too many.
    // Telling the capture it is in portrait is telling it the thing its
    // compensation was written against; the first test it makes then
    // short-circuits and it leaves the bitmap alone.
    //
    // Scoped to the call site, because other readers of this selector in the
    // same code need the truth -- one can choose between a portrait and a
    // landscape layout with it. See capture_lo_ for the whole of that.
    if (!super && !stret && (cs.flags & CachedSel::kInterfaceOrientation) &&
        capture_lo_ && capture_hi_ && screenFollowsOrientation()) {
        const uint32_t from = cpu.lr() & ~1u;
        if (from >= capture_lo_ && from < capture_hi_) {
            // Asked, not assumed: if the receiver turns out not to be a
            // controller this arm does nothing, and a log line that said it
            // had answered would be the reason a later reader stopped looking.
            const bool controller =
                messageable(receiver) &&
                classDescendsFrom(nativeClassOf(receiver),
                                  objc_getClass("UIViewController"));
            if (capture_told_ < 4) {
                ++capture_told_;
                NSLog(@"ios32: the screen capture at %#x asked a %s which way up "
                      @"it is; the screen was turned for this guest, so it is "
                      @"%s",
                      from, nativeClassName(receiver),
                      controller ? "told Portrait" : "left to UIKit's answer "
                                                     "(not a view controller)");
            }
            if (controller) {
                cpu.r[0] = 1;  // UIInterfaceOrientationPortrait
                cpu.pc() = cpu.lr() & ~1u;
                result.handled = true;
                return result;
            }
        }
    }

    // Which way up a controller is.
    //
    // Asked while a turn of the host the launcher has decided is still on its
    // way: UIKit answers this one from the scene, and the scene is upright
    // until the queued turn has run and landed; UIKit of the guest's day had
    // turned the controller inside -makeKeyAndVisible. So the landscape
    // decided is the answer until the scene is in it. See
    // noteTheHostIsBeingTurnedTo.
    //
    // And for a guest whose window the launcher turns, the orientation it is
    // told everywhere else -- what -statusBarOrientation and -[UIDevice
    // orientation] answer -- where UIKit answers from a window and a scene the
    // guest never sees, and in one run of the launcher's turns after a
    // launch it answered portrait to a guest told LandscapeLeft. A Unity 3 game whose
    // plist names its landscape only in the supported array asks its root
    // controller this as it starts and turns its GL view by the answer, so
    // the answer is the one it starts drawing for. A guest given the
    // landscape screen is UIKit's to answer, as before. And for a guest from
    // before iOS 6 the orientation is the controller's own, which the bar does
    // not move. Which answer is interfaceOrientationAControllerIsTold's.
    //
    // Only UIKit's own answer is replaced: a controller whose class answers
    // for itself is sent the message.
    if (!super && !stret && (cs.flags & CachedSel::kInterfaceOrientation) &&
        messageable(receiver) &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIViewController")) &&
        !guestImplements(receiver, "interfaceOrientation")) {
        const int ahead =
            aTurnOfTheHostWasSaid() ? orientationOfTheTurnOnItsWay(sceneInterfaceOrientation()) : 0;
        const int told = hostInterfaceOrientation();
        if (const int to = orientationAControllerAnswers((void*)receiver, told, ahead)) {
            // Said a few times a session, with what UIKit would have said
            // where it can be asked here: on the main thread, as UIKit must
            // be. An answer that differs is the one this arm is for.
            if (!ahead && controller_told_ < 6) {
                ++controller_told_;
                // By the selector, as the guest sent it: this half of the
                // bridge is built for a host with no UIKit in it too.
                const long uikits =
                    [NSThread isMainThread]
                        ? ((long (*)(id, SEL))objc_msgSend)((id)receiver,
                                                            sel_registerName("interfaceOrientation"))
                        : -1;
                NSLog(@"ios32: %s, asked its -interfaceOrientation from %#x, is answered %d, "
                      @"%s (UIKit would have said %@)",
                      nativeClassName(receiver), cpu.lr() & ~1u, to,
                      to == told ? "the orientation the guest is told" : "which is its own and not the bar's",
                      uikits < 0 ? @"nothing: not asked off the main thread"
                                 : [NSString stringWithFormat:@"%ld", uikits]);
            }
            cpu.r[0] = static_cast<uint32_t>(to);
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }

    // The screen the guest is shown. A guest that predates every screen larger
    // than 320x480 points maps touches by assuming that size, so on a
    // modern device its buttons sit hundreds of points from where it thinks
    // they are. IOS32_SCREEN=320x480 hands it the geometry it was built for.
    if (!super && (cs.flags & (CachedSel::kScreenGeometry | CachedSel::kScreenScale)) &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIScreen"))) {
        const char* spec = screenOverride();
        if (spec) {
            unsigned w = 0, h = 0;
            // The rectangle, from the answer that knows which way up iOS
            // would have given it; the scale below from the surface's own
            // spec, because the two differ only in orientation.
            const char* bounds = screenBoundsOverride();
            if (sscanf(bounds, "%ux%u", &w, &h) == 2 && stret &&
                (cs.flags & CachedSel::kScreenGeometry)) {
                float r[4] = {0.0f, 0.0f, static_cast<float>(w),
                              static_cast<float>(h)};
                // -nativeBounds, iOS 8's, from the same fiction: the screen
                // in pixels, upright whichever way the interface is turned --
                // 0,0 640x1136 on an iPhone 5 of iOS 9 (tools/devprobe,
                // fw.device.UIScreen), where the host's own display, 1206x2622
                // in the simulator, was answered beside a 320x568 screen. An
                // app of iOS 8 or later tells one phone from another by it.
                if (strcmp(sel_name, "nativeBounds") == 0) {
                    float scale = 2.0f;
                    if (const char* at = strchr(spec, '@')) scale = atof(at + 1);
                    r[2] = static_cast<float>(std::min(w, h)) * scale;
                    r[3] = static_cast<float>(std::max(w, h)) * scale;
                }
                memory_.writeBytes(cpu.r[0], r, sizeof r);
                cpu.pc() = cpu.lr() & ~1u;
                result.handled = true;
                return result;
            }
            // The scale has to come from the same fiction as the bounds. A game
            // of this era branches on it -- retina assets or not -- and then
            // uses it to turn its 320x480 world into a renderbuffer size. Handed
            // the 3 a modern phone reports, it built a projection for a third of
            // the surface it was drawing into, and two thirds of the title
            // screen fell off the right and bottom edges. 2 is the largest
            // value a 320x480-point device ever had.
            if (!stret && (cs.flags & CachedSel::kScreenScale)) {
                float scale = 2.0f;
                if (const char* at = strchr(spec, '@')) scale = atof(at + 1);
                memcpy(&cpu.r[0], &scale, 4);
                cpu.pc() = cpu.lr() & ~1u;
                result.handled = true;
                return result;
            }
        }
    }
    // -[UIScreenMode size], which is the screen's size in pixels: the same
    // bounds and scale the two answers above give, multiplied out. An app of
    // this era chose its layout by matching it against the screens it knew --
    // 320x480, 640x960, 768x1024 -- and given the simulator's own 1206x2622
    // it matched none of them: two apps built no view at all and handed
    // -addSubview: a nil. A CGSize is eight bytes, which the 32-bit ABI returns
    // through the caller's buffer in r0, as it does the bounds above.
    //
    // Asked of the class the send has already read and vouched for. Every
    // -size there is passes this line, a picture's among them, and reading the
    // receiver's isa again was a third trap into the kernel on a send a guest
    // may make for each pixel of that picture.
    // The class once, not by name through dyld's table for every -size sent:
    // a guest that asks a picture its size in a loop paid that lookup a send.
    static Class const screen_mode_class = objc_getClass("UIScreenMode");
    if (!super && stret && (cs.flags & CachedSel::kScreenModeSize) &&
        classDescendsFrom((const void*)receiver_class, screen_mode_class)) {
        const char* spec = screenOverride();
        unsigned w = 0, h = 0;
        if (spec && sscanf(screenBoundsOverride(), "%ux%u", &w, &h) == 2 &&
            memory_.isWritable(cpu.r[0]) && memory_.isWritable(cpu.r[0] + 7)) {
            float scale = 2.0f;
            if (const char* at = strchr(spec, '@')) scale = atof(at + 1);
            const float px[2] = {w * scale, h * scale};
            memory_.writeBytes(cpu.r[0], px, sizeof px);
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }

    // A window's frame, in the guest's own screen. The launcher fits a guest
    // window to the host's display with a transform, and -[UIView setFrame:]
    // divides by the transform a view carries: a guest that puts its window
    // at [[UIScreen mainScreen] bounds] -- as a guest can from its game loop each
    // time OpenFeint's dashboard closes -- got a bounds of the frame over the
    // fitting scale, 1467x1956 for an iPad's 768x1024 at 0.523, and its
    // EAGLView followed it and built a renderbuffer of that size, so the menu
    // drew into the top-left of a picture twice the size it was shown at.
    // -frame answers in the host's display the same way, and a guest that reads
    // its frame, changes the height and writes it back (an iPhone 5 adaptation)
    // wrote back half of each.
    //
    // So both are answered in the screen the guest was told about, which is
    // what they meant on a device: the size becomes the bounds, and the
    // window moves by the difference between where its middle was on that
    // screen and where it is now, through the window's own transform -- the
    // mapping from the guest's screen to the display is that transform about
    // a fixed point, so a difference needs no more than it. Only windows the
    // guest showed and only while they carry a transform: an upright window
    // the fitting left alone answers as UIKit does.
#if TARGET_OS_IPHONE
    // The keyboard's frame, carried by a view of the guest's from the window it was told in:
    // see carryTheKeyboardsFrame.
    if ((cs.more & CachedSel::kLateCase) && stret && keyboard_centre_ && [NSThread isMainThread] &&
        (!strcmp(sel_name, "convertRect:fromView:") || !strcmp(sel_name, "convertRect:toView:") ||
         !strcmp(sel_name, "convertRect:fromWindow:") || !strcmp(sel_name, "convertRect:toWindow:")) &&
        messageable((id)receiver) && [(id)receiver isKindOfClass:[UIView class]] && memory_.isWritable(cpu.sp()) &&
        memory_.isWritable(cpu.sp() + 15)) {
        uint32_t words[4] = {cpu.r[3], memory_.read<uint32_t>(cpu.sp()), memory_.read<uint32_t>(cpu.sp() + 4),
                             memory_.read<uint32_t>(cpu.sp() + 8)};
        const uint32_t other = memory_.read<uint32_t>(cpu.sp() + 12);
        float rect[4];
        memcpy(rect, words, sizeof rect);
        id const by = other ? (id)objectFor(other) : nil;
        const int carried =
            other && !messageable(by) ? 0 : carryTheKeyboardsFrame((void*)receiver, sel_name, (void*)by, rect);
        if (carried == 1) {
            // The words are the callee's to write over.
            memcpy(words, rect, sizeof words);
            cpu.r[3] = words[0];
            memory_.writeBytes(cpu.sp(), words + 1, 12);
        } else if (carried == 2 && memory_.isWritable(cpu.r[0]) && memory_.isWritable(cpu.r[0] + 15)) {
            memory_.writeBytes(cpu.r[0], rect, sizeof rect);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
    // And a GL view the renderer gave a quarter turn of its own (watchTheTurn),
    // which on a device was an untransformed portrait view filling a portrait
    // window. -[UIView frame] answers a transformed view's bounding box, so the
    // guest read its turned 768x1024 view as 1024x768: cocos2d 0.99's director
    // takes its viewport and its winSize from -[openGLView_ frame], and the
    // scene was drawn into three quarters of the window with its right-hand
    // edge cut. Answered as it was before the turn -- from the corner of its
    // holder when the turn left it centred there, which is where the device had
    // it.
    if (embedded_ && !super && stret && (cs.flags & CachedSel::kWindowFrame) &&
        sel_name[0] == 'f' && [NSThread isMainThread] && messageable((id)receiver) &&
        [(id)receiver isKindOfClass:[UIView class]] &&
        ![(id)receiver isKindOfClass:[UIWindow class]] &&
        [[((UIView*)receiver).layer valueForKey:@"ios32TurnedByLauncher"] boolValue] &&
        memory_.isWritable(cpu.r[0]) && memory_.isWritable(cpu.r[0] + 15)) {
        UIView* v = (UIView*)receiver;
        const CGSize b = v.bounds.size;
        const CGRect around = v.superview ? v.superview.bounds : CGRectMake(0, 0, b.width, b.height);
        float r[4] = {0.0f, 0.0f, static_cast<float>(b.width), static_cast<float>(b.height)};
        // One left upright is where it is in the upright window: left_upright.mm.
        if (placeOfAViewLeftUpright((void*)receiver, "frame", r)) {
        } else if (fabs(v.center.x - CGRectGetMidX(around)) > 0.5 ||
                   fabs(v.center.y - CGRectGetMidY(around)) > 0.5) {
            r[0] = static_cast<float>(v.center.x - b.width / 2);
            r[1] = static_cast<float>(v.center.y - b.height / 2);
        }
        memory_.writeBytes(cpu.r[0], r, sizeof r);
        ++messages_;
        cpu.pc() = cpu.lr() & ~1u;
        result.handled = true;
        return result;
    }
    // And where a touch is in the window, for a guest with such a view: in the
    // upright window of its day. See viewATouchIsAskedOf.
    if (embedded_ && !super && stret && (cs.flags & CachedSel::kLocationInView) && [NSThread isMainThread] &&
        messageable((id)receiver) && memory_.isWritable(cpu.r[0]) && memory_.isWritable(cpu.r[0] + 7)) {
        id const in = cpu.r[3] ? (id)objectFor(cpu.r[3]) : nil;
        UIView* const upright = cpu.r[3] && !messageable(in) ? nil : viewATouchIsAskedOf((id)receiver, in);
        if (upright) {
            const CGPoint at = sel_name[0] == 'p' ? [(UITouch*)receiver previousLocationInView:upright]
                                                  : [(UITouch*)receiver locationInView:upright];
            const float r[2] = {static_cast<float>(at.x), static_cast<float>(at.y)};
            memory_.writeBytes(cpu.r[0], r, sizeof r);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
    // And the frame of a root view UIKit had turned on a device, which lies
    // level in a window that is the long side across here. Before iOS 8 the
    // window stayed the upright screen and the root controller's view lay in
    // it under a quarter turn, its bounds the long side across: -frame, the
    // box such a view fills in its holder, answered {0, 0, 320, 480} while
    // -bounds answered {0, 0, 480, 320}. Here frame and bounds are one
    // rectangle. A guest that makes its landscape picture from the frame with
    // the sides swapped -- height for width, as its author found they had to
    // be -- made an upright bitmap, 320 pixels to the row, and copied it row
    // for row into a store that is 480 to the row: the left 320 columns of
    // each screen, sheared across the glass.
    //
    // So it answers the upright box, as it did there. Only in this mode, and
    // only a controller's own view -- UIKit turned nothing else -- that is the
    // content of its window: straight in the window, or the window's root
    // controller's view in the holder today's UIKit hangs it in. A view that
    // fills a controller's view lay level under the turn and read the long
    // side across on a device too, so a holder of the window's size does not
    // say which this is. The holder can be level already in a window whose own
    // bounds are still upright: the host's turn is on its way, and a thread of
    // the guest's asks before it lands. See aHolderIsItsWindowsSize. Only while the view carries no transform and has its
    // holder's bounds and middle; see theUprightBoxOfALevelContentView, which
    // holds the switch. -bounds is UIKit's, and so is -center: a centre is
    // read to be written, to a view inside this one or back to this one
    // moved, and no -setCenter: here knows the upright window's point from
    // the landscape one's, as the -setFrame: below knows the box.
    //
    // From any thread: a guest's own thread asks this as it builds its
    // screen, and UIKit is read on the main one. See runOnMainThread.
    if (embedded_ && !super && stret && (cs.flags & CachedSel::kWindowFrame) &&
        sel_name[0] == 'f' && screenFollowsOrientation() && screenBoundsUpright() &&
        messageable((id)receiver) && memory_.isWritable(cpu.r[0]) &&
        memory_.isWritable(cpu.r[0] + 15)) {
        __block bool upright = false;
        struct Box {
            float r[4];
        };
        __block Box box = {{0.0f, 0.0f, 0.0f, 0.0f}};
        const id asked = (id)receiver;
        void (^judge)(void) = ^{
            if (![asked isKindOfClass:[UIView class]] || [asked isKindOfClass:[UIWindow class]])
                return;
            UIView* const view = (UIView*)asked;
            UIView* const holder = view.superview;
            UIWindow* const window = view.window;
            if (!holder || !window || !CGAffineTransformIsIdentity(view.transform)) return;
            // The controller as UIView itself names it, not through a guest
            // class's own -nextResponder: this is no moment to run the guest.
            static IMP const next =
                class_getMethodImplementation([UIView class], @selector(nextResponder));
            const id owner = ((id (*)(id, SEL))next)(view, @selector(nextResponder));
            if (![owner isKindOfClass:[UIViewController class]]) return;
            const bool content =
                holder == window ||
                (window.rootViewController == owner &&
                 aHolderIsItsWindowsSize(holder.bounds.size.width, holder.bounds.size.height,
                                         window.bounds.size.width, window.bounds.size.height));
            if (!content) return;
            const CGRect around = holder.bounds;
            const CGSize b = view.bounds.size;
            const CGPoint c = view.center;
            Box found;
            if (!theUprightBoxOfALevelContentView(b.width, b.height, around.size.width,
                                                  around.size.height,
                                                  c.x - CGRectGetMidX(around),
                                                  c.y - CGRectGetMidY(around), found.r))
                return;
            box = found;
            upright = true;
        };
        // Read where it stands on the main thread, as the arms around this
        // one read UIKit, and hopped to it from any other.
        if ([NSThread isMainThread]) {
            judge();
        } else {
            runOnMainThread(judge);
        }
        if (upright) {
            const Box answered = box;
            const float* const r = answered.r;
            memory_.writeBytes(cpu.r[0], r, sizeof answered.r);
            static int told = 0;
            if (told < 4) {
                ++told;
                NSLog(@"ios32: %s's -frame answered the upright box {0, 0, %g, %g}: a "
                      @"device's turned root view filled that in its upright window, "
                      @"and here it lies level in a holder that is {%g, %g}",
                      class_getName(object_getClass((id)receiver)), r[2], r[3], r[3], r[2]);
            }
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
    // And the upright screen given as its frame to the content view of a
    // window that is the long side across. A landscape guest from before iOS 8
    // on the landscape screen is still told the upright rectangle by
    // -[UIScreen bounds], as iOS told it, and one that lays its root view out
    // with `[self.view setFrame:[[UIScreen mainScreen] bounds]]` -- each time it
    // is rotated or laid out -- changed nothing on a device: the window there
    // was upright, the view lay in it under UIKit's quarter turn with bounds
    // the long side across, and the upright rectangle is the box such a view
    // already fills. Here the window is 568x320 itself and the view level in
    // it, so the same frame stood the view upright, 320x568: the engine took
    // its screen size from those bounds, drew its landscape title 640x1136,
    // and the window showed the corner of it the two shapes share. The
    // launcher's own corrections of the view were undone by the next layout.
    //
    // So that frame is what it was on a device, no change of shape: the view
    // has its holder's bounds and its holder's middle. Only in this mode, only
    // the window's content view -- in the window, or in a holder the window's
    // size, as tellControllerWhichWayUp finds it -- only while the view
    // carries no transform, and only for the holder's exact transpose at the
    // origin; see isTheUprightScreenOfALandscapeHolder. -frame of the root
    // view answers that same upright box, in the arm above, so a guest that
    // writes back what it read changes nothing here either.
    if (embedded_ && !super && !stret && (cs.flags & CachedSel::kWindowFrame) &&
        sel_name[0] == 's' && screenFollowsOrientation() && screenBoundsUpright() &&
        [NSThread isMainThread] && messageable((id)receiver) &&
        [(id)receiver isKindOfClass:[UIView class]] &&
        ![(id)receiver isKindOfClass:[UIWindow class]]) {
        UIView* const view = (UIView*)receiver;
        UIView* const holder = view.superview;
        UIWindow* const window = view.window;
        float x, y, fw, fh;
        const uint32_t xw = cpu.r[2], yw = cpu.r[3];
        const uint32_t ww = memory_.read<uint32_t>(cpu.sp());
        const uint32_t hw = memory_.read<uint32_t>(cpu.sp() + 4);
        memcpy(&x, &xw, 4);
        memcpy(&y, &yw, 4);
        memcpy(&fw, &ww, 4);
        memcpy(&fh, &hw, 4);
        const bool content =
            holder && window &&
            (holder == window ||
             (fabs(holder.bounds.size.width - window.bounds.size.width) < 0.5 &&
              fabs(holder.bounds.size.height - window.bounds.size.height) < 0.5));
        if (content && CGAffineTransformIsIdentity(view.transform) &&
            std::isfinite(x) && std::isfinite(y) && std::isfinite(fw) && std::isfinite(fh) &&
            fabs(x) < 0.5 && fabs(y) < 0.5 &&
            isTheUprightScreenOfALandscapeHolder(fw, fh, holder.bounds.size.width,
                                                 holder.bounds.size.height)) {
            const CGRect around = holder.bounds;
            CGRect b = view.bounds;
            b.size = around.size;
            {
                // Outside the section, as the window's own frame is set below.
                HostCall outside(*this);
                view.bounds = b;
                view.center = CGPointMake(CGRectGetMidX(around), CGRectGetMidY(around));
            }
            static int told = 0;
            if (told < 4) {
                ++told;
                NSLog(@"ios32: %s was given the upright screen {%g, %g} as its frame in a "
                      @"holder that is {%g, %g}; a device's turned root view kept its "
                      @"bounds through that, so it has the holder's",
                      class_getName(object_getClass((id)receiver)), fw, fh,
                      around.size.width, around.size.height);
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
    }
    if (embedded_ && !super && (cs.flags & CachedSel::kWindowFrame) &&
        [NSThread isMainThread] &&
        std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=
            guest_windows_.end() &&
        !CGAffineTransformIsIdentity([(UIWindow*)receiver transform]) &&
        Ios32WindowIsFitted((UIWindow*)receiver)) {
        UIWindow* w = (UIWindow*)receiver;
        const CGSize had = w.bounds.size;
        if (stret && memory_.isWritable(cpu.r[0]) && memory_.isWritable(cpu.r[0] + 15)) {
            // Under the guest's own turn of it, where it gave it one, and
            // where the guest put it. See window_places.mm.
            const CGRect f = Ios32GuestsFrameOf(w);
            const float r[4] = {static_cast<float>(f.origin.x), static_cast<float>(f.origin.y),
                                static_cast<float>(f.size.width),
                                static_cast<float>(f.size.height)};
            memory_.writeBytes(cpu.r[0], r, sizeof r);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
        if (!stret) {
            float x, y, fw, fh;
            const uint32_t xw = cpu.r[2], yw = cpu.r[3];
            const uint32_t ww = memory_.read<uint32_t>(cpu.sp());
            const uint32_t hw = memory_.read<uint32_t>(cpu.sp() + 4);
            memcpy(&x, &xw, 4);
            memcpy(&y, &yw, 4);
            memcpy(&fw, &ww, 4);
            memcpy(&fh, &hw, 4);
            if (std::isfinite(x) && std::isfinite(y) && std::isfinite(fw) &&
                std::isfinite(fh) && fw > 0 && fh > 0 && fw < 1e5f && fh < 1e5f) {
                {
                    // Outside the section: moving a window waits for
                    // Foundation's KVO lock, which a guest thread may hold
                    // while it waits for the section. See the controller
                    // view's settle in msgSendBody.
                    HostCall outside(*this);
                    Ios32GuestFramesItsWindow(w, CGRectMake(x, y, fw, fh));
                }
                // Framed as the upright screen, it may be one the launcher
                // keeps upright; framed as anything else, one it keeps no
                // longer. See Ios32AWindowMayStandUpright.
                if (screenFollowsOrientation() && screenBoundsUpright())
                    Ios32AWindowMayStandUpright(w);
                static int told = 0;
                if (told < 6) {
                    ++told;
                    NSLog(@"ios32: the guest put its window at {{%g, %g}, {%g, %g}} on its "
                          @"own screen; that is its bounds, the window carrying a "
                          @"turn of the launcher's (was %gx%g)",
                          x, y, fw, fh, had.width, had.height);
                }
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
    }
#endif

    // A GL view's scale, as it is drawn. A CAEAGLLayer view's contentScaleFactor
    // was 1 until the app set one, and the backend draws a guest's GL layer at
    // that 1 (giveTheLayerItsScale) -- but the view itself is UIKit's, and
    // UIKit gives a view whose scale was never set the screen's again when it
    // moves to a window. A guest that asks its EAGLView after that is
    // told 3, sets a 2304x3072 viewport on a 768x1024 drawable, and shows the
    // bottom-left ninth of a black picture.
    //
    // 1, or the guest screen's own scale for the one kind of GL view UIKit
    // gave that to, or the one the guest chose: see metalGlViewEAGLDefaultScale.
#if TARGET_OS_IPHONE
    float drawn_at = 0.0f;
    if ((cs.more & CachedSel::kLateCase) &&
        embedded_ && !super && !stret && sel_name && sel_name[0] == 'c' &&
        strcmp(sel_name, "contentScaleFactor") == 0 &&
        (drawn_at = metalGlViewEAGLDefaultScale((void*)receiver)) > 0.0f) {
        memcpy(&cpu.r[0], &drawn_at, 4);
        ++messages_;
        cpu.pc() = cpu.lr() & ~1u;
        result.handled = true;
        return result;
    }
#endif

    // A controller's layout guides, as the views they were when the guest was
    // written; see Ios32LayoutGuideView.
#if TARGET_OS_IPHONE
    if ((cs.more & CachedSel::kLateCase) &&
        embedded_ && !super && !stret && sel_name &&
        (sel_name[0] == 't' || sel_name[0] == 'b') &&
        (strcmp(sel_name, "topLayoutGuide") == 0 ||
         strcmp(sel_name, "bottomLayoutGuide") == 0) &&
        [NSThread isMainThread] &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIViewController"))) {
        if (UIView* g = ios32LayoutGuideView((UIViewController*)receiver, sel_name[0] == 't')) {
            static int told = 0;
            if (told < 4) {
                ++told;
                NSLog(@"ios32: %s's %s is a view, as it was on iOS 7", nativeClassName(receiver),
                      sel_name);
            }
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)g));
            result.handled = true;
            return result;
        }
    }
#endif
