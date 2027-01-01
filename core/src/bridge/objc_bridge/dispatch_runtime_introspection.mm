// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: class_*, protocol_*, object_*, sel_* and property_* of the Objective-C runtime, and MSHookFunction.
    // The other half of the hook above: the implementation a hook displaced,
    // reached under the alias it was given. %orig branches here with the
    // guest's registers already holding (self, _cmd, ...) -- objc_msgSend's
    // own layout -- so the whole of the answer is to put the alias where the
    // selector goes and send.
    case 39: {
    if (sym.compare(0, 15, "_ios32_msgorig_") == 0) {
        auto it = orig_send_.find(sym);
        if (it != orig_send_.end() && it->second.first) {
            cpu.r[it->second.second ? 2 : 1] = it->second.first;
            return msgSend(interpreter, false, it->second.second);
        }
    }
    }  // and on into case 40
    // Its function-level sibling, which is a different problem entirely:
    // MSHookFunction rewrites the first instructions of a native function to
    // jump elsewhere, and the functions a tweak wants to hook here are this
    // side's own compiled code rather than anything in the guest's image.
    // Declined out loud, with the name, because a tweak that uses it will
    // otherwise stop at the trap with nothing said.
    case 40: {
    if (sym == "_MSHookFunction") {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: MSHookFunction is not implemented; a tweak can hook "
                  @"methods (MSHookMessageEx) but not functions");
        }
        // The old pointer is what a caller stores and then calls. Left as it
        // was rather than filled with the target: a tweak that calls through
        // an unhooked function still works, and one that calls through a null
        // stops where it can be seen.
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 41
    case 41: {
    if (sym == "_class_addProtocol" || sym == "_class_conformsToProtocol") {
        // By the host's record for the protocol, never the guest's: a protocol
        // the guest names is its own four-word record, and handing that to the
        // host runtime reads a name pointer where the guest wrote none. A
        // record of the guest's resolves to the host's protocol of that name,
        // which is what addGuestProtocols put on the guest's classes; one only
        // the guest declares is registered there, as a class adopting it
        // would have registered it.
        //
        // Both used to answer yes without asking anything, and a yes from
        // class_conformsToProtocol is a claim about one class. Firebase finds
        // the application delegate by walking objc_copyClassList and asking it
        // of each class with UIApplicationDelegate, and swizzles its eight
        // delegate methods into every class that says yes: told yes by all of
        // them, it added those methods to hundreds of a guest's classes, and
        // the next launch took the implementation of each -- thousands of
        // aliases, most of the session's trap reserve. Only the class itself is asked, as the
        // runtime's own function asks; NSObject's -conformsToProtocol: is the
        // one that climbs, and it is answered elsewhere.
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        const ProtocolArg p = readProtocolArg(cpu.r[1]);
        Protocol* proto = (Protocol*)p.host;
        if (!proto && p.guest) {
            proto = sym == "_class_addProtocol"
                        ? (Protocol*)hostProtocolForGuest(p.guest, 0)
                        : (!p.name.empty() ? objc_getProtocol(p.name.c_str()) : nil);
        }
        bool answer = false;
        if (cls && proto && object_isClass((id)cls)) {
            answer = sym == "_class_addProtocol" ? class_addProtocol(cls, proto)
                                                 : class_conformsToProtocol(cls, proto);
        }
        returnToGuest(interpreter, answer ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 42
    case 42: {
    // Every protocol the runtime knows, as the tokens objc_getProtocol
    // answers, in an array the caller frees.
    if (sym == "_objc_copyProtocolList") {
        unsigned n = 0;
        Protocol* __unsafe_unretained* list = objc_copyProtocolList(&n);
        const uint32_t out = n ? libc_.heap().alloc(4 * (n + 1)) : 0;
        for (unsigned i = 0; out && i < n; ++i) memory_.write<uint32_t>(out + 4 * i, opaqueHandle(list[i]));
        if (out) memory_.write<uint32_t>(out + 4 * n, 0);
        free(list);
        if (cpu.r[0] && memory_.regionEnd(cpu.r[0]) >= static_cast<uint64_t>(cpu.r[0]) + 4)
            memory_.write<uint32_t>(cpu.r[0], out ? n : 0);
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    // The images classes come from, as the guest sees them: its own
    // executable for its own classes, and a framework's path, copied, for
    // the host's. objc_copyImageNames lists the guest's own.
    if (sym == "_class_getImageName" || sym == "_objc_copyImageNames") {
        if (sym == "_objc_copyImageNames") {
            const std::string exe = guestExecutablePath();
            const uint32_t out = libc_.heap().alloc(8);
            if (out) {
                memory_.write<uint32_t>(out, guestCString(exe.c_str()));
                memory_.write<uint32_t>(out + 4, 0);
            }
            if (cpu.r[0] && memory_.regionEnd(cpu.r[0]) >= static_cast<uint64_t>(cpu.r[0]) + 4)
                memory_.write<uint32_t>(cpu.r[0], out ? 1 : 0);
            returnToGuest(interpreter, out);
            r.handled = true;
            return r;
        }
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        uint32_t answer = 0;
        if (cls) {
            const bool guest_class = synthesised_classes_.count((const void*)cls) ||
                                     classForGuestAddress(cpu.r[0]) != nullptr;
            const char* host = class_getImageName(cls);
            answer = guest_class ? guestCString(guestExecutablePath().c_str()) : host ? guestCString(host) : 0;
        }
        returnToGuest(interpreter, answer);
        r.handled = true;
        return r;
    }
    if (sym == "_object_isClass") {
        id o = (id)objectFor(cpu.r[0]);
        returnToGuest(interpreter, o && object_isClass(o) ? 1u : 0u);
        r.handled = true;
        return r;
    }
    if (sym == "_objc_getProtocol" || sym == "_protocol_getName" ||
        sym == "_NSStringFromProtocol") {
        if (sym == "_NSStringFromProtocol") {
            // The same name as an NSString, for a protocol of either kind.
            // The generated bridge took tokens alone, so @protocol(Foo) --
            // the guest's own protocol_t, out of __objc_protorefs -- was
            // refused: a guest that keys its dependency-injection container
            // by NSStringFromProtocol raised "key cannot be nil" out of
            // -application:didFinishLaunchingWithOptions:.
            ProtocolArg p = readProtocolArg(cpu.r[0]);
            NSString* name = nil;
            if (p.guest) {
                const std::string n = guestString(memory_.read<uint32_t>(p.guest + kProtoName));
                if (!n.empty()) name = [NSString stringWithUTF8String:n.c_str()];
            } else if (p.host) {
                name = NSStringFromProtocol((Protocol*)p.host);
            }
            returnToGuest(interpreter, name ? handleFor((void*)name) : 0u);
        } else if (sym == "_objc_getProtocol") {
            std::string name = guestString(cpu.r[0]);
            Protocol* p = name.empty() ? nullptr
                                       : objc_getProtocol(name.c_str());
            returnToGuest(interpreter, opaqueHandle(p));
        } else {
            // The guest's own protocol_t already holds its name at a guest
            // address, so that pointer is the answer and a copy would only be
            // a second one. This used to read the token table alone and hand
            // back nothing at all for @protocol(Foo).
            ProtocolArg p = readProtocolArg(cpu.r[0]);
            uint32_t answer = 0;
            if (p.guest) {
                answer = memory_.read<uint32_t>(p.guest + kProtoName);
            } else if (p.host) {
                answer = guestCString(protocol_getName((Protocol*)p.host));
            }
            returnToGuest(interpreter, answer);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 43
    // What a protocol declares, asked for at run time.
    //
    // This is the family a class that adopts a protocol dynamically needs, and
    // protocol_getMethodDescription is the one at the centre of it: given a
    // selector it answers with the type encoding to install a method under,
    // which is what every delegate-proxy library and every NSInvocation-based
    // forwarder reaches for before it calls class_addMethod. Ten of the staged
    // apps import it -- more than any other unanswered name in the corpus --
    // and unanswered it stopped each of them at the trap.
    //
    // Everything below runs off readProtocolArg, so each call answers for a
    // protocol of either kind: one this side found, held as a token, and one
    // the guest's own image carries as a protocol_t. Where the two meet -- a
    // guest protocol that incorporates NSObject, a host protocol asked whether
    // it conforms to one of the guest's -- the comparison is by name, because
    // the name is the only thing the two runtimes' records have in common.
    case 43: {
    if (sym == "_protocol_getMethodDescription") {
        // objc_method_description is {SEL name; char *types;} -- eight bytes,
        // which is past the four ARM returns in a register, so it comes back
        // indirectly: the caller passes a buffer in r0 and every declared
        // argument shifts along one, leaving the fifth on the stack. Read off
        // a real call site rather than assumed:
        //
        //   movs r3, #1        ; isRequiredMethod
        //   ldr  r1, [r0]      ; the protocol, out of __objc_protorefs
        //   movs r0, #1
        //   str  r0, [sp]      ; isInstanceMethod, the fifth argument
        //   add  r0, sp, #4    ; the buffer
        //   blx  _protocol_getMethodDescription
        //   ldr  r1, [sp, #4]  ; .name
        //   ldr  r3, [sp, #8]  ; .types
        //
        // with the selector already in r2. The callee owes that same pointer
        // back in r0, which is what cg_bridge's stret does for a CGRect.
        //
        // That call site is also what says which shape of protocol this has to
        // answer for: the argument is a load from __objc_protorefs, which is
        // what @protocol(Foo) compiles to -- the guest's own protocol_t, not
        // anything this side handed out.
        const uint32_t out = cpu.r[0];
        ProtocolArg p = readProtocolArg(cpu.r[1]);
        const std::string want = guestString(cpu.r[2]);
        const bool required = cpu.r[3] != 0;
        const bool instance = memory_.read<uint32_t>(cpu.sp()) != 0;

        uint32_t name = 0, types = 0;
        if (p.guest) {
            guestProtocolMethod(p.guest, want, required, instance, &name, &types, 0);
        } else if (p.host && !want.empty()) {
            // In the guest's widths: what the guest does with a description
            // is make a method or a signature of it, and it is the guest's
            // function that is then called by those types.
            objc_method_description d = protocol_getMethodDescription(
                (Protocol*)p.host, sel_registerName(want.c_str()), required,
                instance);
            if (d.name) {
                name = guestSelector(sel_getName(d.name));
                types = d.types ? guestCString(typesTheGuestReads(nullptr, (const void*)d.name,
                                                                  nullptr, d.types)
                                                   .c_str())
                                : 0u;
            }
        }
        // A selector the protocol does not declare answers with two nulls,
        // which is the test every caller makes before it uses the rest.
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 8) {
            memory_.write<uint32_t>(out, name);
            memory_.write<uint32_t>(out + 4, types);
        }
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    }  // and on into case 44
    // The whole of one of the four lists, as an array the caller frees. Not
    // recursive: libobjc reports what this protocol itself declares and leaves
    // the incorporated ones to be asked for separately, which is what a caller
    // walking the tree with protocol_copyProtocolList expects.
    //
    // An array is a pointer and a pointer fits in r0, so this one and the two
    // below keep the plain argument order -- the shift above is particular to
    // the call that returns a struct. A real call site has the protocol in
    // r0, the two flags in r1 and r2 and the out-parameter in r3.
    case 44: {
    if (sym == "_protocol_copyMethodDescriptionList") {
        ProtocolArg p = readProtocolArg(cpu.r[0]);
        const bool required = cpu.r[1] != 0;
        const bool instance = cpu.r[2] != 0;
        const uint32_t out_count = cpu.r[3];

        std::vector<std::pair<uint32_t, uint32_t>> descs;
        if (p.guest) {
            descs = guestProtocolMethods(p.guest, required, instance);
        } else if (p.host) {
            unsigned int n = 0;
            objc_method_description* d = protocol_copyMethodDescriptionList(
                (Protocol*)p.host, required, instance, &n);
            for (unsigned int i = 0; d && i < n; ++i) {
                descs.emplace_back(d[i].name ? guestSelector(sel_getName(d[i].name)) : 0u,
                                   d[i].types
                                       ? guestCString(typesTheGuestReads(nullptr, (const void*)d[i].name,
                                                                         nullptr, d[i].types)
                                                          .c_str())
                                       : 0u);
            }
            if (d) free(d);
        }
        if (out_count && memory_.isWritable(out_count) &&
            memory_.regionEnd(out_count) >= static_cast<uint64_t>(out_count) + 4) {
            memory_.write<uint32_t>(out_count, static_cast<uint32_t>(descs.size()));
        }
        // Out of the malloc arena rather than the object heap, and that is the
        // whole difference between an array the guest can give back and one it
        // cannot.
        //
        // This is not an inference about what the guest might do: guests
        // call this and branch to _free with the answer a few bytes later.
        // _free lands in GuestHeap::freeLocked, which returns without doing
        // anything for an address below its own base -- and allocGuest hands
        // out the object heap at 0x40000000, which is below it. So an array
        // built with allocGuest is one the guest frees and keeps for ever.
        // Two words per entry, which is what the struct is over there.
        uint32_t list = 0;
        if (!descs.empty()) {
            list = libc_.heap().alloc(static_cast<uint32_t>(descs.size() * 8));
            for (size_t i = 0; list && i < descs.size(); ++i) {
                memory_.write<uint32_t>(list + static_cast<uint32_t>(i) * 8,
                                     descs[i].first);
                memory_.write<uint32_t>(list + static_cast<uint32_t>(i) * 8 + 4,
                                     descs[i].second);
            }
        }
        returnToGuest(interpreter, list);
        r.handled = true;
        return r;
    }
    }  // and on into case 45
    case 45: {
    if (sym == "_protocol_copyProtocolList") {
        ProtocolArg p = readProtocolArg(cpu.r[0]);
        const uint32_t out_count = cpu.r[1];
        // Each entry goes back in the shape it came in: a sub-protocol of the
        // guest's own record is a guest address the guest may hand straight
        // back to any of these calls, and one of the host's is a token. Both
        // round-trip through readProtocolArg, so the caller cannot tell.
        std::vector<uint32_t> entries;
        if (p.guest) {
            entries = guestProtocolList(p.guest);
        } else if (p.host) {
            unsigned int n = 0;
            Protocol* __unsafe_unretained* subs =
                protocol_copyProtocolList((Protocol*)p.host, &n);
            for (unsigned int i = 0; subs && i < n; ++i) {
                entries.push_back(opaqueHandle(subs[i]));
            }
            if (subs) free(subs);
        }
        if (out_count && memory_.isWritable(out_count) &&
            memory_.regionEnd(out_count) >= static_cast<uint64_t>(out_count) + 4) {
            memory_.write<uint32_t>(out_count, static_cast<uint32_t>(entries.size()));
        }
        // The malloc arena, for the reason given above: the caller frees this
        // one too.
        uint32_t list = 0;
        if (!entries.empty()) {
            list = libc_.heap().alloc(static_cast<uint32_t>(entries.size() * 4));
            for (size_t i = 0; list && i < entries.size(); ++i) {
                memory_.write<uint32_t>(list + static_cast<uint32_t>(i) * 4, entries[i]);
            }
        }
        returnToGuest(interpreter, list);
        r.handled = true;
        return r;
    }
    }  // and on into case 46
    case 46: {
    if (sym == "_protocol_conformsToProtocol" || sym == "_protocol_isEqual") {
        // Identical words are the same protocol whichever kind they are, and
        // that is the answer both calls give first.
        if (cpu.r[0] && cpu.r[0] == cpu.r[1]) {
            returnToGuest(interpreter, 1);
            r.handled = true;
            return r;
        }
        ProtocolArg a = readProtocolArg(cpu.r[0]);
        ProtocolArg b = readProtocolArg(cpu.r[1]);
        bool answer = false;
        if (a && b && !a.name.empty() && !b.name.empty()) {
            if (a.name == b.name) {
                // Two records for one declaration: the guest's image carries
                // its own protocol_t for every protocol it names, including
                // the frameworks' own, so this is the ordinary case and not a
                // corner of one. protocol_isEqual asks nothing further.
                answer = true;
            } else if (sym == "_protocol_isEqual") {
                answer = false;
            } else if (a.guest) {
                answer = guestProtocolConforms(a.guest, b.name, 0);
            } else if (a.host) {
                // A host protocol conforming to one of the guest's is asked of
                // the host runtime, through the host's record for the same
                // name. A name the host has never registered cannot be
                // conformed to by anything this side holds.
                Protocol* want = objc_getProtocol(b.name.c_str());
                answer = want && protocol_conformsToProtocol((Protocol*)a.host, want);
            }
        }
        returnToGuest(interpreter, answer ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 47
    case 47: {
    if (sym == "_object_setClass") {
        // The guest re-labelling one of its own objects -- KVO's own trick,
        // and what an SDK does to observe one. Only between classes this side
        // knows: a raw guest address here is a word that was never a class.
        id obj = (id)objectFor(cpu.r[0]);
        Class cls = (Class)objectFor(cpu.r[1]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[1]);
        Class was = nil;
        if (obj && messageable(obj) && cls && object_isClass((id)cls)) {
            was = object_setClass(obj, cls);
        } else if (cls && object_isClass((id)cls) && cpu.r[0] >= 0x1000 &&
                   !isHandle(cpu.r[0]) && cpu.r[0] % 8 == 0 && memory_.isMapped(cpu.r[0]) &&
                   memory_.regionEnd(cpu.r[0]) >=
                       static_cast<uint64_t>(cpu.r[0]) + class_getInstanceSize(cls) &&
                   memory_.read<uint32_t>(cpu.r[0]) == 0 &&
                   memory_.read<uint32_t>(cpu.r[0] + 4) == 0) {
            // Or an object that is not one yet: zeroed guest bytes, given
            // their class by hand. JSONKit makes every array and dictionary
            // it parses that way -- calloc of class_getInstanceSize, then
            // object_setClass, then -init -- because its +alloc was too slow
            // for it. Without this, every JSON parse sent -init to a
            // block whose isa was still zero. The runtime's own way to make
            // an instance in memory it did not allocate is
            // objc_constructInstance, which writes the isa and runs nothing
            // else; the block stays the guest's, freed by the guest's free().
            obj = objc_constructInstance(cls, memory_.host(cpu.r[0]));
            startAsAllocated(obj);
            if (obj) noteGuestInstance((const void*)obj);
        }
        returnToGuest(interpreter, was ? handleFor((void*)was) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 48
    case 48: {
    if (sym == "_object_getIndexedIvars") {
        // The bytes past an instance's own, which is where a class made with
        // extraBytes keeps them. The guest's own address is the object, so
        // the answer is that address plus the class's instance size.
        const uint32_t obj = cpu.r[0];
        id o = (id)objectFor(obj);
        const void* c = o ? nativeClassOf(o) : nullptr;
        returnToGuest(interpreter,
                      c ? obj + static_cast<uint32_t>(
                                    class_getInstanceSize((Class)c))
                        : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 49
    case 49: {
    if (sym == "_class_addMethod") {
        Class target = (Class)objectFor(cpu.r[0]);
        if (!target) target = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& cs = cachedSelector(cpu.r[1]);
        const uint32_t blk = impBlockFor(cpu.r[2]);
        const bool added = target && cs.sel && cpu.r[2] &&
                           addGuestMethod(target, cs.name, guestString(cpu.r[3]),
                                          blk ? blockInvokeOf(blk) : cpu.r[2], blk);
        returnToGuest(interpreter, added ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 50
    // An instance made by the runtime rather than by +alloc.
    //
    // The nib loader here reaches for this: -[PNControllerLoader
    // load:filesOwner:] builds the objects an archive names without going
    // through the class's own allocator. Out of the guest heap for the same
    // reason every other instance is -- the guest reaches its ivars by
    // arithmetic on a 32-bit self -- and constructed rather than only zeroed,
    // because the runtime is what writes the isa.
    //
    // NSAllocateObject is Foundation's name for the same operation and takes
    // the same two arguments plus a zone, which has meant nothing since the
    // 64-bit runtime. It was generated rather than written, and a generated
    // bridge calls the real function -- so the instance came out of the host's
    // malloc, where no 32-bit address can name it, and the guest was handed a
    // handle for it instead. Its own methods are then refused: an instance of
    // a synthesised class arriving as a handle is one from a session that has
    // ended, which is the only other way it can happen (see the refusal in
    // dispatch, "belongs to a finished session").
    //
    // A guest can build its whole model with
    //
    //     [NSAllocateObject(c, 0, nil) init]
    //
    // and `-init` was declined, so the model was nil for the whole session.
    // Every control on its screen is one line sent to that model, so every
    // button reached the guest, was sent to nil, and did nothing. An app that
    // draws perfectly and answers every tap with silence.
    case 50: {
    if (sym == "_class_createInstance" || sym == "_NSAllocateObject") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        uint32_t addr = 0;
        // Laid out the guest's way where its compiled code expects that; see
        // guestAllocWithZone.
        if (const uint32_t fixed = cls ? fixedLayoutGuestClass((const void*)cls) : 0) {
            const size_t size = std::max<size_t>(class_getInstanceSize(cls),
                                                 guestDeclaredSize((const void*)cls)) + cpu.r[1];
            addr = allocGuest(size);
            if (addr) {
                memset(memory_.host(addr), 0, size);
                memory_.write<uint32_t>(addr, fixed);
                if (id stand_in = (id)standInForFixedLayout(addr, (void*)cls))
                    runGuestCxxConstructors(stand_in, cls);
            }
            returnToGuest(interpreter, addr);
            r.handled = true;
            return r;
        }
        if (cls) {
            size_t size = class_getInstanceSize(cls) + cpu.r[1];
            addr = allocGuest(size);
            if (addr) {
                memset(memory_.host(addr), 0, size);
                startAsAllocated(objc_constructInstance(cls, memory_.host(addr)));
                noteUninitialised(memory_.host(addr), cls);
                noteGuestInstance(memory_.host(addr));
                // The C++ members too, as class_createInstance builds them;
                // see guestAllocWithZone.
                runGuestCxxConstructors((id)memory_.host(addr), cls);
            }
        }
        returnToGuest(interpreter, addr ? handleFor(memory_.host(addr)) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 51
    // And the exact undo of it, which is the only thing this may be. What
    // class_createInstance above hands out is a block of the guest's object
    // heap, so the free half has to be the guest's too: object_dispose's own
    // is libmalloc's free, and libmalloc handed this address to nobody --
    // ___BUG_IN_CLIENT_OF_LIBMALLOC_POINTER_BEING_FREED_WAS_NOT_ALLOCATED is
    // what a guest instance reaching a native teardown produces, and it is the
    // same fault [super dealloc] used to end on.
    //
    // So: destruct through libobjc, which is what clears the weak references
    // and the associated objects, and then give the block back through
    // recycleInstance -- which is what guestDealloc does, at the other end of
    // the same heap, quarantine and corpse mark included. The size comes from
    // the allocation rather than from the class, because createInstance takes
    // extra bytes and a class that was asked for some was given a bigger
    // block than its instances need.
    //
    // An object that is not one of ours is refused rather than freed. It would
    // be a real host allocation and object_dispose would really free it, and
    // this side would be left holding a handle for the memory -- a wrong
    // answer that appears somewhere else, later, as a message to a class
    // pointer that has been reused.
    case 51: {
    if (sym == "_object_dispose") {
        id obj = (id)objectFor(cpu.r[0]);
        // The stand-in a dispatch class's +allocWithZone: answers with, which
        // the overlay disposes of as soon as the real object is made. See
        // osObjectPlaceholder.
        if (!obj || obj == osObjectPlaceholder()) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        const uint8_t* p = reinterpret_cast<const uint8_t*>(obj);
        if (p < memory_.base() || p >= memory_.base() + GuestMemory::kAddressSpace) {
            r.error = "object_dispose: the object is not one this side "
                      "allocated, and freeing it here would free memory the "
                      "host still owns";
            return r;
        }
        const void* cls = nativeClassOf(obj);
        size_t size = allocGuestBlockSize(static_cast<uint32_t>(p - memory_.base()));
        if (!size && cls) {
            size = class_getInstanceSize((Class)const_cast<void*>(cls));
        }
        if (cls) objc_destructInstance(obj);
        recycleInstance(obj, size);
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 52
    // Introspection. Everything here answers with something the guest cannot
    // hold as it stands: a Class is an object and already has a handle, a
    // `const char*` is a host address the guest would dereference, and an
    // Ivar, a Method or an objc_property_t is neither -- so the first goes
    // through handleFor, the second through guestCString, and the third
    // through metadataHandle. Getting that division wrong is not a wrong answer,
    // it is a fault several frames below anything that could name the call.
    case 52: {
    if (sym == "_object_getClass" || sym == "_class_getSuperclass" ||
        sym == "_object_getClassName" || sym == "_class_getName") {
        // An object living in the guest window that the bridge never made a
        // stand-in for -- Swift instantiates a generic's metadata at run time,
        // so `_TtCs24_ContiguousArrayStorage1` is in no __objc_classlist and
        // guest_classes_ has never heard of it. objectFor has nothing better
        // than the raw window address for one of those, and asking the host
        // runtime what class it is reads eight bytes where the guest wrote
        // four: what came back was the object's own address with the next word
        // above it, which handleFor then refused as implausible and the guest
        // was handed nil for its array's class.
        //
        // Its first word is its isa, which is what the guest's own runtime
        // would answer and the only answer the guest can use -- it compares it
        // against class symbols of its own. True of a guest Objective-C
        // instance as much as a Swift one, so the whole window goes this way
        // and nothing is asked what it is.
        id target = (id)objectFor(cpu.r[0]);
        // An object that lives in the guest window and has no stand-in: its
        // first word is its isa, which is what the guest's own runtime would
        // answer and the only answer the guest can use -- it compares what it
        // gets against class symbols of its own. Swift instantiates a
        // generic's metadata at run time, so `_TtCs24_ContiguousArrayStorage1`
        // is in no __objc_classlist and guest_classes_ has never heard of it;
        // asking the host runtime instead reads eight bytes where the guest
        // wrote four, and passing what came back through handleFor minted a
        // handle for a guest address that nothing could then message.
        if (sym == "_object_getClass" || sym == "_class_getSuperclass") {
            const uint8_t* tp = reinterpret_cast<const uint8_t*>(target);
            if (tp && tp >= memory_.base() &&
                tp < memory_.base() + GuestMemory::kAddressSpace) {
                // An isa for an instance, a superclass field for a class:
                // both are words of the guest's own class_t, which is four
                // bytes wide where the host runtime reads eight. Read here
                // rather than asked of libobjc, which was handed the guest
                // window address as a Class and answered with bytes that had
                // nothing to do with a class at all.
                const uint32_t g = static_cast<uint32_t>(tp - memory_.base());
                const uint32_t off =
                    sym == "_object_getClass" ? 0u : kClassSuperclass;
                // Unless the host runtime has written its own isa there, which
                // it has for every Objective-C instance this side made in the
                // window: guestAllocWithZone builds them with
                // objc_constructInstance, and so does object_setClass moving
                // one to a class made at run time. That is libobjc's
                // non-pointer isa, eight bytes with its low bit set, and its
                // first four bytes are the class's low half with the flags
                // or'd in. Aspects read 0xd1c1265 and 0xd1c1267
                // as classes and sent them -instancesRespondToSelector:.
                // Apptimize names a subclass "__ABT_%s" after
                // class_getName(object_getClass(obj)): the odd word named
                // nothing, every table data source got the one class
                // "__ABT_", and UIKit's own layout then raised on an object
                // left with no class -- through Swift frames whose cleanup an
                // exception skips, and the launcher died later in
                // Observation. No guest class_t is at an odd address, and the
                // low bit is the whole of the simulator's magic
                // (ISA_MAGIC_MASK is 1 where pointers are signed or the
                // address space is wide); libobjc decodes its own.
                const bool host_isa = off == 0 &&
                                      memory_.regionEnd(g) >= static_cast<uint64_t>(g) + 8 &&
                                      (memory_.read<uint32_t>(g) & 1u);
                if (!host_isa && memory_.regionEnd(g) >= static_cast<uint64_t>(g) + off + 4) {
                    const uint32_t word = memory_.read<uint32_t>(g + off);
                    // A word that cannot be a class, said where it is read
                    // rather than where it is finally dereferenced. The guest
                    // asks this of a receiver and then messages the answer, so
                    // a first word that is not a class becomes a send to a
                    // number and the fault lands three frames further on, in a
                    // library, with nothing naming the object it came from.
                    // A Realm schema build can read 1 here and die
                    // in swift_dynamicCastClass.
                    if (word && word < 0x1000) {
                        static uint32_t said = 0;
                        if (++said <= 20) {
                            const uint64_t end = memory_.regionEnd(g);
                            NSLog(@"ios32: %s(%#x) reads %#x, which is no "
                                  @"class; the object is %#x..%#llx and its "
                                  @"first words are %#x %#x %#x %#x",
                                  sym.c_str() + 1, cpu.r[0], word, g,
                                  (unsigned long long)end,
                                  end >= g + 4u ? memory_.read<uint32_t>(g) : 0,
                                  end >= g + 8u ? memory_.read<uint32_t>(g + 4) : 0,
                                  end >= g + 12u ? memory_.read<uint32_t>(g + 8) : 0,
                                  end >= g + 16u ? memory_.read<uint32_t>(g + 12) : 0);
                        }
                    }
                    returnToGuest(interpreter, word);
                    r.handled = true;
                    return r;
                }
            }
        }
        Class cls = target ? (sym == "_class_getSuperclass" || sym == "_class_getName"
                                  ? (Class)target
                                  : object_getClass(target))
                           : nil;
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        uint32_t v = 0;
        if (cls) {
            if (sym == "_object_getClass") {
                // A class that is already a guest address is the guest's own
                // answer: Swift instantiates a generic's metadata at run time
                // in the guest heap, and object_getClass on an instance reads
                // exactly that word. Handing it to handleFor minted a token
                // for something nothing could then message. Not a rule about
                // small pointers -- AudioToolbox answers converters below four
                // gigabytes and those really are handles -- but about a value
                // the guest window can account for.
                const uintptr_t ca = reinterpret_cast<uintptr_t>(cls);
                v = (ca < 0x100000000ull && memory_.isMapped((uint32_t)ca))
                        ? static_cast<uint32_t>(ca)
                        : handleFor((void*)cls);
            }
            else if (sym == "_class_getSuperclass")
                v = class_getSuperclass(cls) ? handleFor((void*)class_getSuperclass(cls)) : 0;
            else v = guestCString(guestVisibleClassName(cls).c_str());
        }
        returnToGuest(interpreter, v);
        r.handled = true;
        return r;
    }
    }  // and on into case 53
    // A property by name, and what its attribute string says. The pair is how
    // a model layer of this age decides what to serialise: PNDataModel asks
    // its own class for each key it was given and reads the type letter out of
    // the attributes.
    case 53: {
    if (sym == "_class_getProperty") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        cls = realizedClass(cls);
        std::string name = guestString(cpu.r[1]);
        objc_property_t prop = cls && !name.empty()
                                   ? class_getProperty(cls, name.c_str())
                                   : nullptr;
        returnToGuest(interpreter, metadataHandle(prop));
        r.handled = true;
        return r;
    }
    }  // and on into case 54
    // Every property a class declares, as an array in guest memory.
    //
    // The runtime hands back a malloc'd C array of objc_property_t and a
    // count, and both are host-side: the array has to be rebuilt as guest
    // words holding the tokens the two calls above take, and the count
    // written through the guest's own out-parameter. This is what a model
    // layer that serialises itself asks first -- a guest's
    // -encodeWithCoder: can, and unbridged it archived nothing.
    // The metaclass by name, which is objc_getClass's twin and answered the
    // same way -- through the guest-name table first, because a class this
    // side synthesised is registered under a name of its own making.
    case 54: {
    if (sym == "_objc_getMetaClass") {
        const std::string name = guestString(cpu.r[0]);
        Class c = nullptr;
        if (!name.empty()) {
            c = (Class)classForGuestName(name);
            if (!c) c = objc_getClass(name.c_str());
        }
        returnToGuest(interpreter, c ? handleFor((void*)object_getClass((id)c)) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 55
    // A selector's name. The guest's own selectors are already C strings in
    // its image, so a word that is one comes straight back: turning it into a
    // host SEL and asking libobjc for the name would answer the same
    // characters at a different address, and a guest that compares the two
    // pointers -- which is what a selector table does -- would stop agreeing
    // with itself.
    // Two selectors, and whether they are the same one. libobjc answers this
    // by comparing the pointers, because it uniques every selector it hands
    // out; here they are not all from one place. A guest SEL is the address of
    // its own name (see guestSelector), and the same selector reaches the
    // guest by two routes -- out of its own image's __objc_methname, and
    // minted here when the bridge hands one back -- so `@selector(count)` and
    // the SEL a method_getName answered with are two addresses holding the
    // same eight bytes. Comparing the addresses alone would say those are
    // different selectors, which is a wrong answer nothing would report.
    //
    // So the pointers first, which settles it whenever they came from the same
    // place, and the names otherwise.
    case 55: {
    // Whether a word is a selector at all. A guest SEL is the address of its
    // name, so any word that reads as a name is one sel_registerName would
    // answer with; NULL and a word that reads as nothing are not. MonoTouch's
    // -respondsToSelector: asks before it looks the selector up among the
    // managed type's exports, and a MonoTouch guest's launch stopped at the first one.
    if (sym == "_sel_isMapped") {
        const uint32_t word = cpu.r[0];
        returnToGuest(interpreter, word && memory_.isMapped(word) && !guestString(word).empty() ? 1u : 0u);
        r.handled = true;
        return r;
    }
    if (sym == "_sel_isEqual") {
        const uint32_t lhs = cpu.r[0], rhs = cpu.r[1];
        bool same = lhs == rhs;
        if (!same && lhs && rhs) {
            const std::string a = guestString(lhs);
            same = !a.empty() && a == guestString(rhs);
        }
        returnToGuest(interpreter, same ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 56
    case 56: {
    if (sym == "_sel_getName" || sym == "_sel_getUid") {
        const uint32_t word = cpu.r[0];
        if (sym == "_sel_getUid") {
            const std::string name = guestString(word);
            returnToGuest(interpreter, name.empty() ? 0u : guestSelector(name.c_str()));
        } else if (!word) {
            // libobjc's own answer for no selector, which is a string and
            // never NULL. A swizzler of the era names the method it found by
            // way of sel_getName(method_getName(m)) whether or not it found
            // one, and hands that to +stringWithCString:encoding:. One
            // app's button class asks for a UIButton method today's UIKit
            // does not have, and the NULL raised "NULL cString" out of
            // -application:didFinishLaunchingWithOptions:.
            returnToGuest(interpreter, guestCString("<null selector>"));
        } else {
            returnToGuest(interpreter, word);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 57
    // Every method a class defines, as an array the guest frees. The same
    // shape as class_copyPropertyList below, and each entry is the opaque
    // token method_getName and method_getTypeEncoding already take.
    case 57: {
    if (sym == "_class_copyMethodList") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        cls = realizedClass(cls);
        unsigned int n = 0;
        Method* list = cls ? class_copyMethodList(cls, &n) : nullptr;
        // Without the aliases this side put on the class: a hook's original
        // (ios32orig_) and an exchanged body's (ios32impl_). They are the
        // process's, so a relaunch finds the first launch's on every framework
        // class it touched. A guest that takes the implementation of every
        // method of NSURLSession it can list took those as well, each answer
        // gave an alias an alias of its own, and the second launch spent the
        // whole trap reserve on them; every answer after that was a null.
        unsigned int kept = 0;
        for (unsigned int i = 0; i < n; ++i) {
            const char* name = sel_getName(method_getName(list[i]));
            if (strncmp(name, "ios32orig_", 10) == 0 || strncmp(name, "ios32impl_", 10) == 0 ||
                strncmp(name, "ios32own_", 9) == 0 || strncmp(name, "setIos32own_", 12) == 0)
                continue;
            list[kept++] = list[i];
        }
        n = kept;
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t arr = 0;
        if (list && n) {
            arr = allocGuest(static_cast<size_t>(n) * 4);
            for (unsigned int i = 0; arr && i < n; ++i) {
                // methodHandle rather than opaqueHandle: which class a Method
                // came from is not something a Method says, and
                // -setImplementation needs it to know what class to build the
                // trampoline on. class_get*Method remembered it and this did
                // not, so a swizzler that walks the method list instead of
                // asking by name got a token that could be read and not
                // written -- which is how Logos' substrate-free generator
                // hooks, and why a tweak built that way ran its initialisers
                // and left nothing installed. `cls` is already the metaclass when the
                // caller asked about class methods, so the flag is false: the
                // owner is whatever was passed in.
                memory_.write<uint32_t>(arr + i * 4,
                                     methodHandle(list[i], (void*)cls, false));
            }
        }
        if (list) free(list);
        returnToGuest(interpreter, arr);
        r.handled = true;
        return r;
    }
    }  // and on into case 58
    // A property added at run time. The attributes arrive as an array of two
    // guest pointers each, which is the same {name, value} pair
    // property_copyAttributeList hands back -- so the two are each other's
    // inverse and a guest that reads a property apart and puts it on another
    // class gets what it wrote.
    case 58: {
    if (sym == "_class_addProperty" || sym == "_class_replaceProperty") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        const std::string name = guestString(cpu.r[1]);
        const uint32_t list = cpu.r[2], count = cpu.r[3];
        std::vector<std::string> keep;
        std::vector<objc_property_attribute_t> pairs;
        keep.reserve(count * 2);
        for (uint32_t i = 0; cls && list && i < count && i < 64; ++i) {
            const uint32_t at = list + i * 8;
            if (static_cast<uint64_t>(at) + 8 > memory_.regionEnd(at)) break;
            keep.push_back(guestString(memory_.read<uint32_t>(at)));
            keep.push_back(guestString(memory_.read<uint32_t>(at + 4)));
        }
        for (size_t i = 0; i + 1 < keep.size(); i += 2) {
            pairs.push_back({keep[i].c_str(), keep[i + 1].c_str()});
        }
        bool done = false;
        if (cls && !name.empty()) {
            if (sym == "_class_addProperty") {
                done = class_addProperty(cls, name.c_str(), pairs.data(),
                                         static_cast<unsigned int>(pairs.size()));
            } else {
                class_replaceProperty(cls, name.c_str(), pairs.data(),
                                      static_cast<unsigned int>(pairs.size()));
                done = true;
            }
        }
        returnToGuest(interpreter, done ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 59
    // Every ivar a class declares, in the same shape as the two lists above:
    // a guest array of tokens the guest frees, with the count written through
    // a pointer of its own. What makes an entry useful is that ivar_getName,
    // ivar_getOffset and ivar_getTypeEncoding already take exactly this token,
    // so a serialiser can walk the list and read each field -- which is what
    // a guest's serialiser does.
    case 59: {
    if (sym == "_class_copyIvarList") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        cls = realizedClass(cls);
        unsigned int n = 0;
        Ivar* ivars = cls ? class_copyIvarList(cls, &n) : nullptr;
        // Not the room for framework ivars, which is this side's and no ivar
        // the guest declared; see frameworkIvarCell.
        for (unsigned int i = 0; i < n; ++i) {
            const char* iname = ivar_getName(ivars[i]);
            if (iname && strcmp(iname, "ios32_framework_ivars") == 0) {
                memmove(ivars + i, ivars + i + 1, (n - i - 1) * sizeof(Ivar));
                --n;
                break;
            }
        }
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t list = 0;
        if (ivars && n) {
            list = allocGuest(static_cast<size_t>(n) * 4);
            for (unsigned int i = 0; list && i < n; ++i) {
                memory_.write<uint32_t>(list + i * 4, metadataHandle(ivars[i]));
            }
        }
        if (ivars) free(ivars);
        returnToGuest(interpreter, list);
        r.handled = true;
        return r;
    }
    }  // and on into case 60
    case 60: {
    // A protocol's declared properties, in the same shape, from the host
    // runtime's own protocol of that name -- a guest protocol registered here
    // is one, and a framework's is -- and an empty list where there is none.
    // A guest can walk its model protocols for their properties at launch.
    if (sym == "_protocol_copyPropertyList") {
        ProtocolArg pa = readProtocolArg(cpu.r[0]);
        Protocol* proto = (Protocol*)pa.host;
        if (!proto && !pa.name.empty()) proto = objc_getProtocol(pa.name.c_str());
        unsigned int n = 0;
        objc_property_t* props = proto ? protocol_copyPropertyList(proto, &n) : nullptr;
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t list = 0;
        if (props && n) {
            list = allocGuest(static_cast<size_t>(n) * 4);
            for (unsigned int i = 0; list && i < n; ++i)
                memory_.write<uint32_t>(list + i * 4, metadataHandle(props[i]));
        }
        if (props) free(props);
        returnToGuest(interpreter, list);
        r.handled = true;
        return r;
    }
    if (sym == "_class_copyPropertyList") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        cls = realizedClass(cls);
        unsigned int n = 0;
        objc_property_t* props = cls ? class_copyPropertyList(cls, &n) : nullptr;
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t list = 0;
        if (props && n) {
            list = allocGuest(static_cast<size_t>(n) * 4);
            for (unsigned int i = 0; list && i < n; ++i) {
                memory_.write<uint32_t>(list + i * 4, metadataHandle(props[i]));
            }
        }
        // The runtime's array is this side's to free; the guest's copy of it
        // is the guest's, and free() on the guest heap already knows it.
        if (props) free(props);
        returnToGuest(interpreter, list);
        r.handled = true;
        return r;
    }
    // The same question about protocols, in the same shape, and each entry is
    // the token _objc_getProtocol and _protocol_getName already take.
    //
    // Asked during init rather than during a screen: a guest walks the protocol
    // list of a class it is about to use, and without a bridge the launch stops
    // before anything is drawn at all.
    //
    // What the host runtime says about the class, and nothing invented on top:
    // for a framework class that is the real list, and for a guest class it is
    // whatever the registration put on the stand-in -- which is the same
    // answer -conformsToProtocol: gives, so the two cannot disagree. A class
    // with none answers an empty list, which is a list.
    if (sym == "_class_copyProtocolList") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        cls = realizedClass(cls);
        unsigned int n = 0;
        Protocol* __unsafe_unretained* protos =
            cls ? class_copyProtocolList(cls, &n) : nullptr;
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t list = 0;
        if (protos && n) {
            list = allocGuest(static_cast<size_t>(n) * 4);
            for (unsigned int i = 0; list && i < n; ++i) {
                memory_.write<uint32_t>(list + i * 4, opaqueHandle(protos[i]));
            }
        }
        if (protos) free(protos);
        returnToGuest(interpreter, list);
        r.handled = true;
        return r;
    }
    }  // and on into case 61
    // A property's attributes taken apart, which is what a model layer reads
    // rather than the string: Realm asks for the list and looks for `R` and
    // for the ivar name. Both of these hand back memory the caller frees, so
    // both allocate on the guest heap -- and the array is one block with the
    // strings alongside it in their own, because free() here is the guest's
    // and it frees exactly what it was given.
    case 61: {
    if (sym == "_property_copyAttributeList") {
        auto prop = (objc_property_t)opaqueFor(cpu.r[0]);
        unsigned int n = 0;
        objc_property_attribute_t* list =
            prop ? property_copyAttributeList(prop, &n) : nullptr;
        const uint32_t out = cpu.r[1];
        if (out && memory_.isWritable(out) &&
            memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, n);
        }
        uint32_t arr = 0;
        if (list && n) {
            arr = allocGuest(static_cast<size_t>(n) * 8);
            for (unsigned int i = 0; arr && i < n; ++i) {
                memory_.write<uint32_t>(arr + i * 8, guestCString(list[i].name));
                const std::string value =
                    strcmp(list[i].name, "T") == 0
                        ? propertyTypeTheGuestReads((const void*)prop, list[i].value)
                        : list[i].value;
                memory_.write<uint32_t>(arr + i * 8 + 4, guestCString(value.c_str()));
            }
        }
        if (list) free(list);
        returnToGuest(interpreter, arr);
        r.handled = true;
        return r;
    }
    }  // and on into case 62
    case 62: {
    if (sym == "_property_copyAttributeValue") {
        auto prop = (objc_property_t)opaqueFor(cpu.r[0]);
        const std::string want = guestString(cpu.r[1]);
        char* v = prop && !want.empty()
                      ? property_copyAttributeValue(prop, want.c_str())
                      : nullptr;
        const uint32_t out =
            !v ? 0u
               : guestCString((want == "T" ? propertyTypeTheGuestReads((const void*)prop, v)
                                           : std::string(v))
                                  .c_str());
        if (v) free(v);
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    }  // and on into case 63
    case 63: {
    if (sym == "_property_getAttributes" || sym == "_property_getName") {
        auto prop = (objc_property_t)opaqueFor(cpu.r[0]);
        const std::string s = !prop ? std::string()
                              : sym == "_property_getAttributes"
                                  ? attributesTheGuestReads((const void*)prop)
                                  : property_getName(prop);
        returnToGuest(interpreter, prop ? guestCString(s.c_str()) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 64
    // Ivars, which is how a guest reads a field it has only the name of. The
    // offset is the host class's, and that is the right one: a guest class is
    // registered here with the ivars its own image declared, so the layout the
    // runtime reports is the layout the guest's own code computes.
    case 64: {
    if (sym == "_class_getInstanceVariable" || sym == "_class_getClassVariable") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        cls = realizedClass(cls);
        std::string name = guestString(cpu.r[1]);
        Ivar iv = cls && !name.empty()
                      ? (sym == "_class_getInstanceVariable"
                             ? class_getInstanceVariable(cls, name.c_str())
                             : class_getClassVariable(cls, name.c_str()))
                      : nullptr;
        returnToGuest(interpreter, metadataHandle(iv));
        r.handled = true;
        return r;
    }
    }  // and on into case 65
    case 65: {
