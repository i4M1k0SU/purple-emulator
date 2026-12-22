// Part of core/src/bridge/cg_bridge.mm: CgBridge::foundation()'s chain, first half: CFRunLoop, CFData, CFString, CFArray, CFSet, CFBag and CFError.
    if (sym == "_CFRunLoopGetCurrent") {
        ++calls_;
        // Guest code runs on whichever host thread is pumping it, and that is
        // the main one, so the loop it means is this one.
        give(CFRunLoopGetCurrent());
        return true;
    }

    // A URL's string, as the guest's era spelled it. The generated bridge
    // called the real CFURLGetString, which says "file:///var/..." where the
    // systems before iOS 7 said "file://localhost/var/..."; a guest of 2008
    // that skips strlen("file://localhost") characters of this answer to get
    // its path loses the path's first two characters, opens nothing and goes
    // on to size a buffer from a length of -1. See ObjCBridge::eraURLString,
    // which -[NSURL absoluteString] is answered through as well; any other
    // URL, and every URL for a guest of iOS 7 or later, is CF's own string.
    // Here, in the half the macOS harness has too, so that a probe can ask.
    if (sym == "_CFURLGetString") {
        ++calls_;
        void* url = obj(a.u());
        give(url ? objc.eraURLString(url, (void*)CFURLGetString((CFURLRef)url)) : nullptr);
        return true;
    }

    // CoreFoundation's no-copy constructors, over bytes in the guest's memory.
    // The deallocator is the guest's choice and its default -- NULL, or
    // kCFAllocatorDefault -- frees the bytes with the host's malloc when the
    // object goes, which for a guest block is
    // ___BUG_IN_CLIENT_OF_LIBMALLOC_POINTER_BEING_FREED_WAS_NOT_ALLOCATED on
    // the spot. So the bytes are lent, as -initWithBytesNoCopy:length: lends
    // them: kCFAllocatorNull, the guest's arena keeping the memory until the
    // session ends. There is no other kind of buffer to decide about: the
    // pointer is a guest word, every guest word is an address in the window,
    // and one that names nothing mapped there makes nothing.
    //
    // And the deallocator that says "leave the bytes alone" could not be
    // told from the default one: the guest read kCFAllocatorNull out of a
    // cell the bind left zeroed, as it reads kCFAllocatorDefault. So a guest
    // that asked for exactly this -- a stream over bytes it keeps, made with
    // kCFAllocatorNull -- had them freed all the same by a generated bridge
    // that passed the word through, and the stream's last release, which
    // came at the stop, took the launcher down in free. Every constructor
    // that takes bytes and a deallocator is answered here for that reason,
    // the stream and the Pascal string with the rest.
    //
    // The constant is a handle now -- see ObjCBridge::allocatorConstant --
    // and these lend all the same: whichever deallocator the guest names,
    // null, the system's, malloc's or a handle of its own making, the bytes
    // are the window's and no host allocator may be handed them. What the
    // handle changes is the first argument. A creation whose *allocator* is
    // kCFAllocatorNull makes nothing on a device, and dispatch answers that
    // before this is reached; see ObjCBridge::makesWithAllocator.
    if (sym == "_CFDataCreateWithBytesNoCopy" || sym == "_CFStringCreateWithBytesNoCopy" ||
        sym == "_CFStringCreateWithCharactersNoCopy" || sym == "_CFStringCreateWithCStringNoCopy" ||
        sym == "_CFReadStreamCreateWithBytesNoCopy" || sym == "_CFStringCreateWithPascalStringNoCopy") {
        ++calls_;
        a.u();  // the allocator: the null one never arrives, any other makes it as the default does
        const uint32_t at = a.u();
        auto lent = [&](uint64_t n) { return at && memory.isMapped(at) && at + n <= memory.regionEnd(at); };
        CFTypeRef made = nullptr;
        if (sym == "_CFDataCreateWithBytesNoCopy") {
            const uint32_t n = a.u();
            if (lent(n)) made = CFDataCreateWithBytesNoCopy(nullptr, memory.host(at), n, kCFAllocatorNull);
        } else if (sym == "_CFStringCreateWithBytesNoCopy") {
            const uint32_t n = a.u(), encoding = a.u();
            const Boolean external = a.u() != 0;
            if (lent(n))
                made = CFStringCreateWithBytesNoCopy(nullptr, memory.host(at), n, encoding, external, kCFAllocatorNull);
        } else if (sym == "_CFStringCreateWithCharactersNoCopy") {
            const uint32_t n = a.u();
            if (lent(2ull * n))
                made = CFStringCreateWithCharactersNoCopy(nullptr, (const UniChar*)memory.host(at), n, kCFAllocatorNull);
        } else if (sym == "_CFReadStreamCreateWithBytesNoCopy") {
            const uint32_t n = a.u();
            if (lent(n)) made = CFReadStreamCreateWithBytesNoCopy(nullptr, memory.host(at), n, kCFAllocatorNull);
        } else if (sym == "_CFStringCreateWithPascalStringNoCopy") {
            // A length byte and that many after it.
            const uint32_t encoding = a.u();
            if (lent(1) && lent(1ull + *memory.host(at)))
                made = CFStringCreateWithPascalStringNoCopy(nullptr, (ConstStr255Param)memory.host(at), encoding,
                                                            kCFAllocatorNull);
        } else {
            const uint32_t encoding = a.u();
            const uint64_t n = at && memory.isMapped(at) ? strnlen((const char*)memory.host(at), memory.regionEnd(at) - at) + 1 : 0;
            if (n && lent(n)) made = CFStringCreateWithCStringNoCopy(nullptr, (const char*)memory.host(at), encoding, kCFAllocatorNull);
        }
        // The Create's reference is the guest's, as every other constructor
        // here hands one over: its CFRelease takes it away.
        ret(made ? objc.handleFor((void*)made) : 0);
        return true;
    }

    // A mutable string over characters the guest keeps: (allocator, chars,
    // length, capacity, the external characters' allocator). The last is who
    // grows the buffer when an edit needs more than its capacity and who
    // frees it when the string goes, and for a guest block neither can be the
    // host's malloc: realloc and free of a pointer into the window both
    // abort. kCFAllocatorNull is not the answer it is above: a string made
    // with it that outgrows its buffer moves to a block CoreFoundation
    // allocates for it and, having been told the contents are not its to
    // free, never frees -- measured on this host, a block for every string
    // that grew.
    //
    // So the string is given an allocator of its own that lends. A block in
    // the guest's window is never freed, and is grown by copying it into a
    // block of the host's; a block of the host's is the host's to grow and to
    // free. What the guest sees is what CoreFoundation says it may count on.
    // An edit within the capacity is made in its buffer, where it can read
    // it. One past the capacity moves the string off the buffer, which keeps
    // the characters it had: the device's default allocator would have moved
    // them too, with realloc, and a guest that keeps the buffer itself is the
    // one that gives a larger one with CFStringSetExternalCharactersNoCopy
    // first -- which is generated, and only changes the pointer. The buffer
    // is the guest's until the session ends either way.
    if (sym == "_CFStringCreateMutableWithExternalCharactersNoCopy") {
        ++calls_;
        a.u();  // the allocator
        const uint32_t at = a.u(), n = a.u(), capacity = a.u();
        // No characters is a string that will be given some later, and has
        // room for none until then.
        const bool whole = at ? memory.isMapped(at) && at + 2ull * capacity <= memory.regionEnd(at) : capacity == 0;
        CFMutableStringRef made = nullptr;
        if (whole && n <= capacity) {
            // The window's bounds and not the memory: the string can outlive
            // the session in a host object's keeping, and all that is asked
            // about a guest block then is whether it is one.
            struct Window {
                uintptr_t from, to;
                bool has(const void* p) const { return uintptr_t(p) >= from && uintptr_t(p) < to; }
            };
            const uintptr_t base = uintptr_t(memory.host(0));
            auto* window = new Window{base, base + (uintptr_t(1) << 32)};
            CFAllocatorContext lending = {};
            lending.info = window;
            lending.release = [](const void* info) { delete static_cast<const Window*>(info); };
            lending.allocate = [](CFIndex size, CFOptionFlags, void*) -> void* { return malloc(size_t(size)); };
            lending.reallocate = [](void* p, CFIndex size, CFOptionFlags, void* info) -> void* {
                const auto* w = static_cast<const Window*>(info);
                if (!w->has(p)) return realloc(p, size_t(size));
                // As much as is asked for and no more than the window has
                // from here on: how long the guest's block is nobody said.
                void* grown = malloc(size_t(size));
                if (grown) memcpy(grown, p, std::min<uintptr_t>(uintptr_t(size), w->to - uintptr_t(p)));
                return grown;
            };
            lending.deallocate = [](void* p, void* info) {
                if (!static_cast<const Window*>(info)->has(p)) free(p);
            };
            // With no retain in the context the info is the allocator's from
            // here on, and its release is what gives it back.
            CFAllocatorRef lender = CFAllocatorCreate(kCFAllocatorDefault, &lending);
            if (lender) {
                made = CFStringCreateMutableWithExternalCharactersNoCopy(
                    nullptr, at ? (UniChar*)memory.host(at) : nullptr, n, capacity, lender);
                CFRelease(lender);  // the string's now, and gone with it
            } else {
                delete window;
            }
        }
        ret(made ? objc.handleFor((void*)made) : 0);
        return true;
    }

    // The rest of CFArray that takes a value, a range or a function. A range
    // is two guest words, location and length, passed as themselves; a value
    // is a handle unless the array holds plain pointers, in which case it is
    // the guest's own word. A comparator is guest code and is entered once
    // per comparison, with the two values and the context it gave.
    // A guest block, where the container holds objects, goes in as the native
    // block that stands for it. Its own bytes are not an object to the host:
    // their first word is a cell of the guest's, and the container's retain
    // reads that as a class. Apptimize keeps a block per view in a dictionary
    // from its -willMoveToSuperview: hook, and the first view UIKit moves takes
    // the launcher down in objc_retain.
    auto asObject = [&](uint32_t g) -> const void* {
        if (objc.isGuestBlockLiteral(g)) return objc.blockFor(g, nullptr);
        return obj(g);
    };
    auto member = [&](const void* container, uint32_t g) -> const void* {
        return objc.holdsPlainPointers(container) ? reinterpret_cast<const void*>(uintptr_t(g))
                                                  : asObject(g);
    };
    auto guestWord = [&](const void* container, const void* v) -> uint32_t {
        if (objc.holdsPlainPointers(container))
            return static_cast<uint32_t>(reinterpret_cast<uintptr_t>(v));
        return v ? objc.handleFor(const_cast<void*>(v)) : 0;
    };
    // The guest's own value retain and release, run where CoreFoundation runs
    // them: the retain as a value goes in, its answer being what is kept, and
    // the release as one comes out -- replaced or removed. A container whose
    // callbacks are guest code is one of plain pointers to this side (see
    // holdsObjects), so without these nothing kept what it held alive:
    // a guest whose value callbacks are `[value retain]` and `[value release]`
    // releases each value itself the moment it has gone in, and the next send
    // to one finds a dead object. Not run when the container itself goes: that
    // is CoreFoundation letting go of it, on whatever thread and after whatever
    // session, and a value never released is a leak where one released into a
    // dead guest is not survivable.
    auto guestValueCallback = [&](uint32_t fn, uint32_t word) -> uint32_t {
        uint64_t result = word;
        std::string why;
        if (fn && !objc.callGuestPointer(fn, {0, word}, {}, &result, &why)) {
            NSLog(@"ios32: a container's value callback %#x FAILED: %s", fn, why.c_str());
            return word;
        }
        return static_cast<uint32_t>(result);
    };
    // {version, retain, release, copyDescription, equal}: the two that keep a
    // value alive, where they are the guest's own functions. A framework
    // function in either slot is not run from here -- holdsObjects has already
    // read such a struct as one of objects.
    auto guestValueCallbacksAt = [&](uint32_t callbacks) {
        ObjCBridge::GuestValueCallbacks found;
        if (!callbacks || !memory.isMapped(callbacks) ||
            uint64_t(callbacks) + 12 > memory.regionEnd(callbacks)) {
            return found;
        }
        found.retain = memory.read<uint32_t>(callbacks + 4);
        found.release = memory.read<uint32_t>(callbacks + 8);
        if (Loader::isTrap(found.retain)) found.retain = 0;
        if (Loader::isTrap(found.release)) found.release = 0;
        return found;
    };
    // CFStringAppendFormatAndArguments(string, options, format, va_list): the
    // fourth of CoreFoundation's format calls, the other three being answered
    // in the Objective-C bridge's dispatch. The list is the guest's -- a
    // pointer into its own memory at the next four-byte word -- so it is
    // walked there, by the same walk -initWithFormat:arguments: takes, and
    // never handed to CoreFoundation, which would read it as an arm64 va_list
    // and take two guest words for every argument.
    //
    // Appended only to a string that can be appended to, and the class does
    // not say which that is: every CFString, constant ones included, is an
    // __NSCFString and answers yes to being an NSMutableString. What an
    // immutable one does with an append is raise, out of this bridge and
    // through a guest that did not ask for a raise, so the raise is caught
    // and the string left as it was.
    if (sym == "_CFStringAppendFormatAndArguments") {
        ++calls_;
        id target = (id)obj(a.u());
        a.u();  // formatOptions, which nothing reads
        auto format = (NSString*)obj(a.u());
        const uint32_t list = a.u();
        if (format && [target isKindOfClass:NSMutableString.class]) {
            const std::string built = objc.formatFromGuestVaList(format.UTF8String ?: "", list);
            if (NSString* text = [NSString stringWithUTF8String:built.c_str()]) {
                @try {
                    [(NSMutableString*)target appendString:text];
                } @catch (NSException* refused) {
                    NSLog(@"ios32: CFStringAppendFormatAndArguments on a string that "
                          @"cannot be appended to: %@", ios32::exceptionForTheLog(refused));
                }
            }
        }
        return true;
    }
    // The pointer into a CFData's own bytes. The generator refuses both of
    // these -- see docs/generated_bridges_refused.txt -- because what they answer is
    // a host address, and a guest cannot follow one.
    //
    // So the bytes are mirrored into the guest's own memory and the mirror's
    // address is what comes back. One mirror per CFData, kept for as long as
    // the session runs, because the guest is entitled to hold the pointer for
    // as long as the data lives and has no way to tell this side when it stops
    // -- and refreshed on every call, so a mutable data that grew or changed
    // between two calls reads correctly through the second one.
    //
    // A mutable data the guest makes is made in its own memory, so that the
    // pointer CFDataGetMutableBytePtr hands back is the data's own bytes and
    // what the guest writes through it is what the data holds. A host data
    // could only ever give it the mirror below: a guest that reads a picture
    // out of a file with fread into that pointer and makes the CGImage from the
    // data gets a blank one.
    if (sym == "_CFDataCreateMutable" || sym == "_CFDataCreateMutableCopy") {
        ++calls_;
        a.u();  // allocator
        const uint32_t capacity = a.u();
        auto from = sym == "_CFDataCreateMutableCopy" ? static_cast<CFDataRef>(obj(a.u())) : nullptr;
        const uint32_t len = from ? static_cast<uint32_t>(CFDataGetLength(from)) : 0;
        void* made = objc.makeGuestMutableData(from ? CFDataGetBytePtr(from) : nullptr, len, capacity);
        // The heap is full: a host data, which is what this always was, and
        // whose byte pointer is the mirror.
        if (!made) {
            made = (void*)(from ? CFDataCreateMutableCopy(nullptr, capacity, from)
                                : CFDataCreateMutable(nullptr, capacity));
        }
        give(made);
        return true;
    }
    if (sym == "_CFDataGetBytePtr" || sym == "_CFDataGetMutableBytePtr") {
        ++calls_;
        auto d = static_cast<CFDataRef>(obj(a.u()));
        if (!d) { ret(0); return true; }
        // One of the above, or an NSMutableData the bridge built the same
        // way: its bytes are already the guest's.
        if (const uint32_t own = objc.guestAddressOfData(d)) {
            ret(own);
            return true;
        }
        const CFIndex len = CFDataGetLength(d);
        const uint8_t* src = CFDataGetBytePtr(d);
        // Bytes that are in the window already -- a class of the guest's
        // under NSData answering -bytes with a buffer of its own, which is
        // what CFData asks an object that is not one of its own -- are where
        // they are: the guest's word, and what it writes there is written.
        if (src && len >= 0 && src >= memory.base() &&
            src + len <= memory.base() + GuestMemory::kAddressSpace) {
            ret(static_cast<uint32_t>(src - memory.base()));
            return true;
        }
        // Keyed on the data rather than on the call, so the guest gets the
        // same address every time and a pointer it kept stays good. On the
        // bridge rather than in a static, so that it is this session's: see
        // ObjCBridge::cfDataMirrors.
        auto& mirrors = objc.cfDataMirrors();
        auto it = mirrors.find(d);
        if (it == mirrors.end() || it->second.second < len) {
            uint32_t at = objc.allocGuest(static_cast<size_t>(len) + 1);
            if (!at) { ret(0); return true; }
            it = mirrors.insert_or_assign(d, std::make_pair(at, (uint32_t)len)).first;
        }
        if (len > 0 && src) memcpy(memory.host(it->second.first), src, (size_t)len);
        // A guest writing through the mutable form writes into the mirror, and
        // nothing carries that back. Said once rather than silently, because a
        // wrong answer here looks exactly like the data never changing.
        if (sym == "_CFDataGetMutableBytePtr") {
            static bool said = false;
            if (!said) {
                said = true;
                NSLog(@"ios32: CFDataGetMutableBytePtr gives the guest a copy; "
                       "writes through it do not reach the CFData");
            }
        }
        ret(it->second.first);
        return true;
    }
    // The immutable form, whose values arrive as a guest array of handles
    // rather than one at a time. A guest builds one inside drawRect: -- for the
    // gradient stops it hands to CGGradientCreateWithColors -- so without it
    // the view draws nothing and the run ends on the trap.
    if (sym == "_CFArrayCreate") {
        ++calls_;
        a.u();  // allocator
        uint32_t values = a.u();
        uint32_t count = a.u();
        // The same question the mutable one below answers: null callbacks
        // mean a container of plain pointers, and the values are then stored
        // as they resolve rather than retained as objects -- or as the guest's
        // own retain answers, where the callbacks are its own.
        const uint32_t callbacks = a.u();
        const bool objects = holdsObjects(callbacks, {"_kCFTypeArrayCallBacks"});
        const ObjCBridge::GuestValueCallbacks guest_values =
            objects ? ObjCBridge::GuestValueCallbacks{} : guestValueCallbacksAt(callbacks);
        std::vector<const void*> items;
        for (uint32_t i = 0; values && i < count; ++i) {
            const uint32_t slot = values + i * 4;
            if (!memory.isMapped(slot) || slot + 4 > memory.regionEnd(slot)) break;
            uint32_t word = memory.read<uint32_t>(slot);
            if (guest_values.retain) word = guestValueCallback(guest_values.retain, word);
            void* item = objects ? obj(word) : reinterpret_cast<void*>(uintptr_t(word));
            if (!item && objects) break;
            items.push_back(item);
        }
        CFArrayRef made = CFArrayCreate(nullptr, items.data(),
                                        static_cast<CFIndex>(items.size()),
                                        objects ? &kCFTypeArrayCallBacks
                                                : nullptr);
        objc.noteHoldsPlainPointers(made, !objects, !objects);
        if (!objects) objc.noteGuestValueCallbacks(made, guest_values);
        give((void*)made);
        return true;
    }
    // The callbacks argument decides what the array *is*, and it used to be
    // thrown away here.
    //
    // A null one makes a container of plain pointers: nothing is retained
    // going in, nothing released coming out, and the values need not be
    // objects at all. That is a deliberate and ordinary thing to ask for: a
    // guest can keep its data as one C array of records and put the address
    // of each into a CFMutableArray to order them. Given the CFType callbacks
    // instead, the first -addObject: retains a struct whose first word is a
    // loop counter, and the process dies in objc_retain reading it as a class.
    // Every element after that comes back out as a handle to something the
    // guest had never allocated, so even surviving the retain leaves it
    // dereferencing the wrong memory.
    //
    // Objects or plain pointers is the whole of what is told apart; see
    // holdsObjects for how a callbacks argument is read as one or the other.
    // Callbacks that are functions of the guest's own make plain pointers too,
    // and their retain and release are then run from here as values go in and
    // come out, the way the dictionary's are. A guest may keep a table in an
    // array whose retain is `CFRetain(value)` written as a function of its own,
    // and fill it with CFArrayAppendArray from a plist.
    //
    // The null answer is also told to the Objective-C bridge, because nothing
    // about the container says it afterwards. A CFMutableArray is a
    // `__NSCFArray` whichever callbacks it was made with, and the guard on
    // what a collection may be handed reads the class and can see no
    // difference -- so it would refuse every -addObject: on such an array and
    // take the guest's thread with it. See noteHoldsPlainPointers.
    if (sym == "_CFArrayCreateMutable") {
        ++calls_;
        a.u();  // allocator
        a.u();  // capacity, which CFArrayCreateMutable only takes as a hint
        const uint32_t callbacks = a.u();
        const bool objects = holdsObjects(callbacks, {"_kCFTypeArrayCallBacks"});
        CFMutableArrayRef made = CFArrayCreateMutable(
            nullptr, 0, objects ? &kCFTypeArrayCallBacks : nullptr);
        objc.noteHoldsPlainPointers(made, !objects, !objects);
        if (!objects) objc.noteGuestValueCallbacks(made, guestValueCallbacksAt(callbacks));
        give((void*)made);
        return true;
    }
    // Walking an array by calling a guest function per element. The applier is
    // guest code and the two things it is handed are a value and a context it
    // gave, so both cross the same way an element crosses anywhere else: the
    // context is the guest's own word, passed back untouched, and the value
    // becomes a handle unless the array was made to hold plain pointers, in
    // which case it already is one. Mono walks its assembly list this way at
    // load.
    //
    // The range is honoured rather than the whole array, and clamped: a caller
    // that asks past the end gets the elements that exist, where the real one
    // would have raised. Nothing here can raise into the guest.
    if (sym == "_CFArrayApplyFunction") {
        ++calls_;
        auto v = static_cast<CFArrayRef>(obj(a.u()));
        const uint32_t loc = a.u();
        const uint32_t len = a.u();
        const uint32_t fn = a.u();
        const uint32_t context = a.u();
        if (!v || !fn) return true;
        const uint32_t count = static_cast<uint32_t>(CFArrayGetCount(v));
        const uint32_t first = std::min(loc, count);
        const uint32_t last = std::min(count, len > count - first ? count : first + len);
        const bool plain = objc.holdsPlainPointers(v);
        for (uint32_t i = first; i < last; ++i) {
            const void* item = CFArrayGetValueAtIndex(v, i);
            const uint32_t g =
                plain ? static_cast<uint32_t>(reinterpret_cast<uintptr_t>(item))
                      : (item ? objc.handleFor(const_cast<void*>(item)) : 0);
            uint64_t rv = 0;
            std::string why;
            if (!objc.callGuestPointer(fn, {g, context}, {}, &rv, &why)) {
                NSLog(@"ios32: CFArrayApplyFunction callback failed: %s", why.c_str());
                return true;
            }
        }
        return true;
    }
    if (sym == "_CFArrayAppendValue" || sym == "_CFArrayRemoveAllValues" ||
        sym == "_CFArrayGetCount" || sym == "_CFArrayGetValueAtIndex") {
        ++calls_;
        auto v = static_cast<CFMutableArrayRef>(obj(a.u()));
        if (sym == "_CFArrayGetCount") {
            ret(v ? static_cast<uint32_t>(CFArrayGetCount(v)) : 0);
        } else if (sym == "_CFArrayRemoveAllValues") {
            if (!v) return true;
            const uint32_t release = objc.guestValueCallbacks(v).release;
            std::vector<uint32_t> held;
            if (release) {
                for (CFIndex i = 0, n = CFArrayGetCount(v); i < n; ++i)
                    held.push_back(guestWord(v, CFArrayGetValueAtIndex(v, i)));
            }
            CFArrayRemoveAllValues(v);
            for (uint32_t word : held) guestValueCallback(release, word);
        } else if (sym == "_CFArrayAppendValue") {
            // A plain-pointer array keeps the guest's word itself, which
            // objectFor would have answered null for and the append dropped.
            //
            // Null included. An array made with no callbacks holds whatever it
            // is given and nought is a value like any other: a guest may pad a
            // table with `while (CFArrayGetCount(a) <= i)
            // CFArrayAppendValue(a, NULL);`, and with the null dropped the
            // count never moves and the launch spins there for good. An array
            // of objects is still not given one -- its retain callback would be
            // handed nil, which on a device is the crash.
            uint32_t word = a.u();
            if (!v) return true;
            if (const uint32_t retain = objc.guestValueCallbacks(v).retain)
                word = guestValueCallback(retain, word);
            const void* item = member(v, word);
            if (item || objc.holdsPlainPointers(v)) CFArrayAppendValue(v, item);
        } else {
            uint32_t i = a.u();
            ret(v && i < CFArrayGetCount(v) ? guestWord(v, CFArrayGetValueAtIndex(v, i)) : 0);
        }
        return true;
    }

    auto clampRange = [](CFIndex count, uint32_t loc, uint32_t len) -> CFRange {
        const CFIndex l = std::min<CFIndex>(loc, count);
        return CFRangeMake(l, std::min<CFIndex>(len, count - l));
    };
    if (sym == "_CFArraySetValueAtIndex" || sym == "_CFArrayInsertValueAtIndex") {
        ++calls_;
        auto v = static_cast<CFMutableArrayRef>(obj(a.u()));
        const uint32_t i = a.u();
        uint32_t g = a.u();
        if (v && i <= CFArrayGetCount(v)) {
            const CFIndex n = CFArrayGetCount(v);
            const ObjCBridge::GuestValueCallbacks guest_values = objc.guestValueCallbacks(v);
            const bool replaces = sym == "_CFArraySetValueAtIndex" && i < n;
            const uint32_t old = replaces && guest_values.release
                                     ? guestWord(v, CFArrayGetValueAtIndex(v, i))
                                     : 0;
            if (guest_values.retain) g = guestValueCallback(guest_values.retain, g);
            const void* item = member(v, g);
            if (sym == "_CFArrayInsertValueAtIndex") CFArrayInsertValueAtIndex(v, i, item);
            // Setting at the count is appending, as the real one allows.
            else CFArraySetValueAtIndex(v, i, item);
            if (replaces && guest_values.release) guestValueCallback(guest_values.release, old);
        }
        return true;
    }
    // One array's values onto the end of another, each crossing as it would
    // one at a time: out of the source as the guest would read it -- a handle
    // for an object, the word itself for a plain pointer -- and into the
    // destination through its own retain, if that is the guest's. The two
    // need not agree: a guest may append the dictionaries of a plist it has
    // just read, an array of objects, onto one whose callbacks are its own.
    // Handed straight to CoreFoundation, the destination keeps each
    // dictionary's host address, the guest reads back its low half, and the
    // next CFDictionaryGetValue dies in CoreFoundation's type check.
    if (sym == "_CFArrayAppendArray") {
        ++calls_;
        auto v = static_cast<CFMutableArrayRef>(obj(a.u()));
        auto from = static_cast<CFArrayRef>(obj(a.u()));
        const uint32_t loc = a.u(), len = a.u();
        if (!v || !from) return true;
        const CFRange r = clampRange(CFArrayGetCount(from), loc, len);
        const uint32_t retain = objc.guestValueCallbacks(v).retain;
        for (CFIndex i = r.location; i < r.location + r.length; ++i) {
            uint32_t word = guestWord(from, CFArrayGetValueAtIndex(from, i));
            if (retain) word = guestValueCallback(retain, word);
            const void* item = member(v, word);
            if (item || objc.holdsPlainPointers(v)) CFArrayAppendValue(v, item);
        }
        return true;
    }
    if (sym == "_CFArrayRemoveValueAtIndex") {
        ++calls_;
        auto v = static_cast<CFMutableArrayRef>(obj(a.u()));
        const uint32_t i = a.u();
        if (!v || i >= CFArrayGetCount(v)) return true;
        const uint32_t release = objc.guestValueCallbacks(v).release;
        const uint32_t old = release ? guestWord(v, CFArrayGetValueAtIndex(v, i)) : 0;
        CFArrayRemoveValueAtIndex(v, i);
        if (release) guestValueCallback(release, old);
        return true;
    }
    if (sym == "_CFArrayGetFirstIndexOfValue" || sym == "_CFArrayGetLastIndexOfValue" ||
        sym == "_CFArrayContainsValue" || sym == "_CFArrayGetCountOfValue") {
        ++calls_;
        auto v = static_cast<CFArrayRef>(obj(a.u()));
        const uint32_t loc = a.u(), len = a.u(), g = a.u();
        if (!v) { ret(sym == "_CFArrayContainsValue" || sym == "_CFArrayGetCountOfValue" ? 0 : ~0u); return true; }
        const CFRange r = clampRange(CFArrayGetCount(v), loc, len);
        const void* item = member(v, g);
        if (sym == "_CFArrayContainsValue") ret(CFArrayContainsValue(v, r, item) ? 1 : 0);
        else if (sym == "_CFArrayGetCountOfValue") ret(static_cast<uint32_t>(CFArrayGetCountOfValue(v, r, item)));
        else if (sym == "_CFArrayGetFirstIndexOfValue")
            ret(static_cast<uint32_t>(CFArrayGetFirstIndexOfValue(v, r, item)));
        else ret(static_cast<uint32_t>(CFArrayGetLastIndexOfValue(v, r, item)));
        return true;
    }
    if (sym == "_CFArrayReplaceValues") {
        // (array, range, newValues, newCount): a guest array of words.
        ++calls_;
        auto v = static_cast<CFMutableArrayRef>(obj(a.u()));
        const uint32_t loc = a.u(), len = a.u(), values = a.u(), n = a.u();
        if (!v || n > (1u << 20) || (n && memory.regionEnd(values) < uint64_t(values) + n * 4ull))
            return true;
        const ObjCBridge::GuestValueCallbacks guest_values = objc.guestValueCallbacks(v);
        const CFRange r = clampRange(CFArrayGetCount(v), loc, len);
        std::vector<uint32_t> replaced;
        if (guest_values.release) {
            for (CFIndex i = r.location; i < r.location + r.length; ++i)
                replaced.push_back(guestWord(v, CFArrayGetValueAtIndex(v, i)));
        }
        std::vector<const void*> items(n);
        for (uint32_t i = 0; i < n; ++i) {
            uint32_t word = memory.read<uint32_t>(values + i * 4);
            if (guest_values.retain) word = guestValueCallback(guest_values.retain, word);
            items[i] = member(v, word);
        }
        CFArrayReplaceValues(v, r, items.data(), n);
        for (uint32_t word : replaced) guestValueCallback(guest_values.release, word);
        return true;
    }
    if (sym == "_CFArraySortValues" || sym == "_CFArrayBSearchValues") {
        ++calls_;
        auto v = static_cast<CFMutableArrayRef>(obj(a.u()));
        const uint32_t loc = a.u(), len = a.u();
        const uint32_t sought = sym == "_CFArrayBSearchValues" ? a.u() : 0;
        const uint32_t cmp = a.u(), context = a.u();
        if (!v || !cmp) { ret(loc); return true; }
        const CFRange r = clampRange(CFArrayGetCount(v), loc, len);
        std::vector<uint32_t> words(static_cast<size_t>(r.length));
        for (CFIndex i = 0; i < r.length; ++i)
            words[i] = guestWord(v, CFArrayGetValueAtIndex(v, r.location + i));
        bool failed = false;
        auto compare = [&](uint32_t x, uint32_t y) -> int32_t {
            uint64_t rv = 0;
            std::string why;
            if (!failed && !objc.callGuestPointer(cmp, {x, y, context}, {}, &rv, &why)) {
                NSLog(@"ios32: %s's comparator FAILED: %s", sym.c_str(), why.c_str());
                failed = true;
            }
            return static_cast<int32_t>(rv);
        };
        if (sym == "_CFArraySortValues") {
            // Stable, as CFArraySortValues is: equal values keep their order.
            std::stable_sort(words.begin(), words.end(),
                             [&](uint32_t x, uint32_t y) { return compare(x, y) < 0; });
            if (!failed) {
                for (CFIndex i = 0; i < r.length; ++i)
                    CFArraySetValueAtIndex(v, r.location + i, member(v, words[i]));
            }
            return true;
        }
        // The index of a match, or where the value would go: the first one
        // greater, or the end of the range when nothing is.
        CFIndex lo = 0, hi = r.length;
        while (lo < hi && !failed) {
            const CFIndex mid = (lo + hi) / 2;
            const int32_t c = compare(words[mid], sought);
            if (c == 0) { lo = mid; break; }
            if (c < 0) lo = mid + 1; else hi = mid;
        }
        ret(static_cast<uint32_t>(r.location + lo));
        return true;
    }

    // Two strings compared. A null one compares as the empty string rather
    // than reaching CoreFoundation, which reads its isa and takes the launcher
    // with it. An engine of the era cut its text into lines, and a line past
    // the last was a key with no string in it; its width came from a nil
    // struct-return send, which on a device left whatever native frames had
    // written there and here leaves the last line's real width, so the key
    // went on to the cache and was compared. The range is held to the first
    // string, as CFStringFindWithOptions's is, because CoreFoundation
    // raises on one that runs past it.
    if (sym == "_CFStringCompare" || sym == "_CFStringCompareWithOptions" ||
        sym == "_CFStringCompareWithOptionsAndLocale") {
        ++calls_;
        auto s1 = static_cast<CFStringRef>(obj(a.u()));
        auto s2 = static_cast<CFStringRef>(obj(a.u()));
        const bool ranged = !(sym == "_CFStringCompare");
        CFIndex at = 0, n = 0;
        if (ranged) {
            at = static_cast<int32_t>(a.u());
            n = static_cast<int32_t>(a.u());
        }
        const CFStringCompareFlags options = a.u();
        const CFLocaleRef locale = sym == "_CFStringCompareWithOptionsAndLocale"
                                       ? static_cast<CFLocaleRef>(obj(a.u()))
                                       : nullptr;
        if (!s1) s1 = CFSTR("");
        if (!s2) s2 = CFSTR("");
        const CFIndex len = CFStringGetLength(s1);
        if (!ranged) {
            n = len;
        } else {
            at = std::min(std::max<CFIndex>(at, 0), len);
            n = std::min(std::max<CFIndex>(n, 0), len - at);
        }
        const CFComparisonResult r = CFStringCompareWithOptionsAndLocale(
            s1, s2, CFRangeMake(at, n), options, locale);
        ret(static_cast<uint32_t>(static_cast<int32_t>(r)));
        return true;
    }
    // A character, or a run of them, read where the guest asks -- including
    // past the end. 32-bit CF checked the index only in its debug build: a
    // CF-made string, which nearly every string of that era was, answered an
    // index past its end with whatever followed its characters, and the guest
    // went on. Here a short string is an NSTaggedPointerString, CF hands it to
    // -characterAtIndex:, and that raises -- so a text layout that looks for a
    // newline one past each line break its measuring gave it ends the session
    // on a short label. Past the end is answered with nothing (U+0000) instead,
    // said once.
    if (sym == "_CFStringGetCharacterAtIndex" || sym == "_CFStringGetCharacters") {
        ++calls_;
        auto s = static_cast<CFStringRef>(obj(a.u()));
        const CFIndex len = s ? CFStringGetLength(s) : 0;
        static bool said = false;
        auto past = [&](CFIndex at, CFIndex n) {
            if (said) return;
            said = true;
            NSLog(@"ios32: %s asked for %ld character(s) at %ld of a string of %ld; "
                  @"what is past the end is answered as U+0000, where 32-bit CF read on",
                  sym.c_str() + 1, (long)n, (long)at, (long)len);
        };
        if (sym == "_CFStringGetCharacterAtIndex") {
            const CFIndex at = static_cast<int32_t>(a.u());
            if (!s || at < 0 || at >= len) {
                if (s) past(at, 1);
                ret(0);
            } else {
                ret(CFStringGetCharacterAtIndex(s, at));
            }
            return true;
        }
        const CFIndex at = static_cast<int32_t>(a.u()), n = static_cast<int32_t>(a.u());
        const uint32_t out = a.u();
        if (!s || at < 0 || n <= 0 || n > (1 << 24) ||
            memory.regionEnd(out) < static_cast<uint64_t>(out) + static_cast<uint64_t>(n) * 2) {
            return true;
        }
        auto* chars = reinterpret_cast<UniChar*>(memory.host(out));
        const CFIndex inside = std::max<CFIndex>(0, std::min<CFIndex>(n, len - at));
        if (inside > 0) CFStringGetCharacters(s, CFRangeMake(at, inside), chars);
        if (inside < n) {
            past(at, n);
            memset(chars + inside, 0, static_cast<size_t>(n - inside) * sizeof(UniChar));
        }
        return true;
    }
    // A copy of a container is the same kind of container. CoreFoundation
    // copies the callbacks with the values, so a copy of a plain-pointer one
    // is plain-pointer too -- but nothing about the copy says so to the
    // Objective-C bridge, which would then hand its words back as handles
    // to whatever host object they happened to name. So the copy is told
    // what its source was, guest callbacks included, and those callbacks'
    // retain is run on every value it now holds, as CoreFoundation's copy
    // runs the source's.
    if (sym == "_CFArrayCreateCopy" || sym == "_CFArrayCreateMutableCopy" ||
        sym == "_CFDictionaryCreateCopy" || sym == "_CFDictionaryCreateMutableCopy" ||
        sym == "_CFSetCreateCopy" || sym == "_CFSetCreateMutableCopy") {
        ++calls_;
        a.u();  // allocator
        const bool is_mutable = sym == "_CFArrayCreateMutableCopy" ||
                                sym == "_CFDictionaryCreateMutableCopy" ||
                                sym == "_CFSetCreateMutableCopy";
        if (is_mutable) a.u();  // capacity, only ever a hint
        const void* from = obj(a.u());
        const CFTypeID type = from ? CFGetTypeID((CFTypeRef)from) : 0;
        CFTypeRef made = nullptr;
        std::vector<const void*> values;
        if (type == CFArrayGetTypeID()) {
            auto v = static_cast<CFArrayRef>(from);
            made = is_mutable ? CFArrayCreateMutableCopy(nullptr, 0, v) : CFArrayCreateCopy(nullptr, v);
            values.resize(static_cast<size_t>(CFArrayGetCount(v)));
            CFArrayGetValues(v, CFRangeMake(0, CFArrayGetCount(v)), values.data());
        } else if (type == CFDictionaryGetTypeID()) {
            auto d = static_cast<CFDictionaryRef>(from);
            made = is_mutable ? CFDictionaryCreateMutableCopy(nullptr, 0, d) : CFDictionaryCreateCopy(nullptr, d);
            values.resize(static_cast<size_t>(CFDictionaryGetCount(d)));
            CFDictionaryGetKeysAndValues(d, nullptr, values.data());
        } else if (type == CFSetGetTypeID()) {
            auto s = static_cast<CFSetRef>(from);
            made = is_mutable ? CFSetCreateMutableCopy(nullptr, 0, s) : CFSetCreateCopy(nullptr, s);
            values.resize(static_cast<size_t>(CFSetGetCount(s)));
            CFSetGetValues(s, values.data());
        }
        if (made) {
            const bool plain_keys = objc.holdsPlainKeys(from);
            const bool plain_values = objc.holdsPlainPointers(from);
            if (plain_keys || plain_values) {
                objc.noteHoldsPlainPointers(made, plain_keys, plain_values);
                const ObjCBridge::GuestValueCallbacks guest_values = objc.guestValueCallbacks(from);
                objc.noteGuestValueCallbacks(made, guest_values);
                if (guest_values.retain) {
                    for (const void* v : values) guestValueCallback(guest_values.retain, guestWord(from, v));
                }
            }
        }
        give((void*)made);
        return true;
    }

    // CFSet, made the way CFArray is: the standard CFType callbacks give an
    // NSMutableSet of objects, and null ones a set of plain pointers -- the
    // guest's own words, compared and hashed as numbers -- which the ObjC
    // bridge is told about for the reason the array's is.
    if (sym == "_CFSetCreateMutable" || sym == "_CFSetCreate") {
        ++calls_;
        a.u();  // allocator
        const bool from_values = sym == "_CFSetCreate";
        const uint32_t values = from_values ? a.u() : 0;
        const uint32_t n = a.u();  // capacity, or the count of values
        const uint32_t callbacks = a.u();
        const bool objects =
            holdsObjects(callbacks, {"_kCFTypeSetCallBacks", "_kCFCopyStringSetCallBacks"});
        CFMutableSetRef made =
            CFSetCreateMutable(nullptr, 0, objects ? &kCFTypeSetCallBacks : nullptr);
        objc.noteHoldsPlainPointers(made, !objects, !objects);
        // A guest's own retain and release, run as the array's and the
        // dictionary's are: the retain as a value goes in, the release as one
        // comes out. {version, retain, release, copyDescription, equal, hash}.
        const ObjCBridge::GuestValueCallbacks guest_values =
            objects ? ObjCBridge::GuestValueCallbacks{} : guestValueCallbacksAt(callbacks);
        if (!objects) objc.noteGuestValueCallbacks(made, guest_values);
        if (from_values && n <= (1u << 20) && memory.regionEnd(values) >= uint64_t(values) + n * 4ull) {
            for (uint32_t i = 0; i < n; ++i) {
                uint32_t word = memory.read<uint32_t>(values + i * 4);
                const void* item = member(made, word);
                if (!item || CFSetContainsValue(made, item)) continue;
                if (guest_values.retain) item = member(made, guestValueCallback(guest_values.retain, word));
                if (item) CFSetAddValue(made, item);
            }
        }
        give((void*)made);
        return true;
    }
    if (sym == "_CFSetAddValue" || sym == "_CFSetRemoveValue" || sym == "_CFSetSetValue" ||
        sym == "_CFSetReplaceValue" || sym == "_CFSetContainsValue" ||
        sym == "_CFSetGetValue" || sym == "_CFSetGetCountOfValue") {
        ++calls_;
        auto s = static_cast<CFMutableSetRef>(obj(a.u()));
        const uint32_t g = a.u();
        const void* item = s ? member(s, g) : nullptr;
        if (!s || !item) { ret(0); return true; }
        const bool changes = sym == "_CFSetAddValue" || sym == "_CFSetRemoveValue" ||
                             sym == "_CFSetSetValue" || sym == "_CFSetReplaceValue";
        const ObjCBridge::GuestValueCallbacks guest_values =
            changes ? objc.guestValueCallbacks(s) : ObjCBridge::GuestValueCallbacks{};
        if (guest_values.retain || guest_values.release) {
            // Which of the four takes the value, and which lets one go: Add
            // only a new one, Replace only over an old one, Set either way,
            // Remove only an old one -- each retained or released once.
            const void* old = nullptr;
            const bool had = CFSetGetValueIfPresent(s, item, &old);
            const uint32_t old_word = had ? guestWord(s, old) : 0;
            const bool takes = sym == "_CFSetSetValue" || (sym == "_CFSetAddValue" && !had) ||
                               (sym == "_CFSetReplaceValue" && had);
            const bool lets_go = had && sym != "_CFSetAddValue";
            if (sym == "_CFSetRemoveValue") {
                CFSetRemoveValue(s, item);
            } else if (takes) {
                const uint32_t kept =
                    guest_values.retain ? guestValueCallback(guest_values.retain, g) : g;
                // Whatever the retain answered, null included: a set of plain
                // pointers holds the word it is given.
                const void* value = member(s, kept);
                if (had) CFSetReplaceValue(s, value);
                else CFSetAddValue(s, value);
            }
            if (lets_go && guest_values.release) guestValueCallback(guest_values.release, old_word);
            return true;
        }
        if (sym == "_CFSetAddValue") CFSetAddValue(s, item);
        else if (sym == "_CFSetRemoveValue") CFSetRemoveValue(s, item);
        else if (sym == "_CFSetSetValue") CFSetSetValue(s, item);
        else if (sym == "_CFSetReplaceValue") CFSetReplaceValue(s, item);
        else if (sym == "_CFSetContainsValue") ret(CFSetContainsValue(s, item) ? 1 : 0);
        else if (sym == "_CFSetGetCountOfValue") ret(static_cast<uint32_t>(CFSetGetCountOfValue(s, item)));
        else ret(guestWord(s, CFSetGetValue(s, item)));
        return true;
    }
    // Emptied, each value let go of through the guest's own release where the
    // set has one.
    if (sym == "_CFSetRemoveAllValues") {
        ++calls_;
        auto s = static_cast<CFMutableSetRef>(obj(a.u()));
        if (!s) return true;
        const uint32_t release = objc.guestValueCallbacks(s).release;
        std::vector<const void*> held;
        if (release) {
            held.resize(static_cast<size_t>(CFSetGetCount(s)));
            CFSetGetValues(s, held.data());
        }
        CFSetRemoveAllValues(s);
        for (const void* v : held) guestValueCallback(release, guestWord(s, v));
        return true;
    }
    if (sym == "_CFSetGetValueIfPresent") {
        ++calls_;
        auto s = static_cast<CFSetRef>(obj(a.u()));
        const uint32_t g = a.u(), out = a.u();
        const void* found = nullptr;
        const Boolean got = s && CFSetGetValueIfPresent(s, member(s, g), &found);
        if (out && memory.regionEnd(out) >= uint64_t(out) + 4)
            memory.write<uint32_t>(out, got ? guestWord(s, found) : 0);
        ret(got ? 1 : 0);
        return true;
    }
    if (sym == "_CFSetGetValues" || sym == "_CFSetApplyFunction") {
        ++calls_;
        auto s = static_cast<CFSetRef>(obj(a.u()));
        const uint32_t to = a.u(), context = sym == "_CFSetApplyFunction" ? a.u() : 0;
        const CFIndex n = s ? CFSetGetCount(s) : 0;
        if (n <= 0 || n > (1 << 20)) return true;
        std::vector<const void*> items(static_cast<size_t>(n));
        CFSetGetValues(s, items.data());
        if (sym == "_CFSetGetValues") {
            if (memory.regionEnd(to) < uint64_t(to) + uint64_t(n) * 4) return true;
            for (CFIndex i = 0; i < n; ++i)
                memory.write<uint32_t>(to + static_cast<uint32_t>(i) * 4, guestWord(s, items[i]));
            return true;
        }
        // Each member taken first and the guest entered once per member, the
        // same order and count CFSetApplyFunction would give.
        for (const void* item : items) {
            std::string why;
            if (!objc.callGuestPointer(to, {guestWord(s, item), context}, {}, nullptr, &why)) {
                NSLog(@"ios32: CFSetApplyFunction callback failed: %s", why.c_str());
                break;
            }
        }
        return true;
    }

    // CFBag, which is CFSet with a count per member, made the same way.
    if (sym == "_CFBagCreateMutable") {
        a.u();  // allocator
        a.u();  // capacity
        const bool objects =
            holdsObjects(a.u(), {"_kCFTypeBagCallBacks", "_kCFCopyStringBagCallBacks"});
        CFMutableBagRef made =
            CFBagCreateMutable(nullptr, 0, objects ? &kCFTypeBagCallBacks : nullptr);
        objc.noteHoldsPlainPointers(made, !objects, !objects);
        give((void*)made);
        return true;
    }
    if (sym == "_CFBagAddValue" || sym == "_CFBagRemoveValue" || sym == "_CFBagContainsValue" ||
        sym == "_CFBagGetCountOfValue" || sym == "_CFBagSetValue") {
        auto b = static_cast<CFMutableBagRef>(obj(a.u()));
        const void* item = b ? member(b, a.u()) : nullptr;
        if (!b || !item) { ret(0); return true; }
        if (sym == "_CFBagAddValue") CFBagAddValue(b, item);
        else if (sym == "_CFBagRemoveValue") CFBagRemoveValue(b, item);
        else if (sym == "_CFBagSetValue") CFBagSetValue(b, item);
        else if (sym == "_CFBagContainsValue") ret(CFBagContainsValue(b, item) ? 1 : 0);
        else ret(static_cast<uint32_t>(CFBagGetCountOfValue(b, item)));
        return true;
    }
    // Every member as many times as it is in the bag, into the guest's array
    // or through its function, as CFSet's are.
    if (sym == "_CFBagGetValues" || sym == "_CFBagApplyFunction") {
        ++calls_;
        auto b = static_cast<CFBagRef>(obj(a.u()));
        const uint32_t to = a.u(), context = sym == "_CFBagApplyFunction" ? a.u() : 0;
        const CFIndex n = b ? CFBagGetCount(b) : 0;
        if (n <= 0 || n > (1 << 20)) return true;
        std::vector<const void*> items(static_cast<size_t>(n));
        CFBagGetValues(b, items.data());
        if (sym == "_CFBagGetValues") {
            if (memory.regionEnd(to) < uint64_t(to) + uint64_t(n) * 4) return true;
            for (CFIndex i = 0; i < n; ++i)
                memory.write<uint32_t>(to + static_cast<uint32_t>(i) * 4, guestWord(b, items[i]));
            return true;
        }
        for (const void* item : items) {
            std::string why;
            if (!objc.callGuestPointer(to, {guestWord(b, item), context}, {}, nullptr, &why)) {
                NSLog(@"ios32: CFBagApplyFunction callback failed: %s", why.c_str());
                break;
            }
        }
        return true;
    }

    // ---- strings, formatters and the rest of CoreFoundation's plain calls
    //
    // A CFRange is two guest words and an out-range is two guest words
    // written back; everything else here is a handle.
    auto range2 = [&]() { const uint32_t l = a.u(); return CFRangeMake(l, a.u()); };
    auto putRange = [&](uint32_t at, CFRange r) {
        if (at && memory.regionEnd(at) >= uint64_t(at) + 8) {
            memory.write<uint32_t>(at, static_cast<uint32_t>(r.location));
            memory.write<uint32_t>(at + 4, static_cast<uint32_t>(r.length));
        }
    };
    auto getRange = [&](uint32_t at, CFRange* r) {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 8) return false;
        *r = CFRangeMake(static_cast<int32_t>(memory.read<uint32_t>(at)),
                         static_cast<int32_t>(memory.read<uint32_t>(at + 4)));
        return true;
    };
    if (sym == "_CFStringFindCharacterFromSet") {
        auto str = static_cast<CFStringRef>(obj(a.u()));
        auto set = static_cast<CFCharacterSetRef>(obj(a.u()));
        const CFRange in = range2();
        const CFOptionFlags options = a.u();
        const uint32_t out = a.u();
        CFRange found{kCFNotFound, 0};
        const Boolean got = str && set && in.location >= 0 &&
                            in.location + in.length <= CFStringGetLength(str) &&
                            CFStringFindCharacterFromSet(str, set, in, options, &found);
        if (got) putRange(out, found);
        ret(got ? 1 : 0);
        return true;
    }
    // Every attribute in force at an index, and the run they hold over.
    if (sym == "_CFAttributedStringGetAttributes") {
        auto as = static_cast<CFAttributedStringRef>(obj(a.u()));
        const uint32_t loc = a.u();
        const uint32_t out = a.u();
        if (!as || static_cast<CFIndex>(loc) >= CFAttributedStringGetLength(as)) {
            ret(0);
            return true;
        }
        CFRange effective{0, 0};
        give(const_cast<void*>(static_cast<const void*>(
            CFAttributedStringGetAttributes(as, loc, out ? &effective : nullptr))));
        if (out) putRange(out, effective);
        return true;
    }
    // The hash NSString's -hash gives, which is CFHash of the same string.
    if (sym == "_CFStringHashNSString") {
        auto str = static_cast<CFStringRef>(obj(a.u()));
        ret(str ? static_cast<uint32_t>(CFHash(str)) : 0);
        return true;
    }
    // (allocator, domain, code, keys, values, count): the two arrays are the
    // guest's words for the user info's objects, each resolved before the
    // dictionary is made.
    if (sym == "_CFErrorCreateWithUserInfoKeysAndValues") {
        a.u();  // allocator
        auto domain = static_cast<CFStringRef>(obj(a.u()));
        const CFIndex code = static_cast<int32_t>(a.u());
        const uint32_t keys = a.u(), values = a.u();
        const int32_t n = static_cast<int32_t>(a.u());
        std::vector<const void*> ks, vs;
        GuestMemory& gm = interpreter.memoryRef();
        for (int32_t i = 0; i < n && i < 4096; ++i) {
            const uint32_t ka = keys + 4 * static_cast<uint32_t>(i), va = values + 4 * static_cast<uint32_t>(i);
            if (gm.regionEnd(ka) < static_cast<uint64_t>(ka) + 4 || gm.regionEnd(va) < static_cast<uint64_t>(va) + 4)
                break;
            const void* k = obj(gm.read<uint32_t>(ka));
            const void* v = obj(gm.read<uint32_t>(va));
            if (!k || !v) continue;
            ks.push_back(k);
            vs.push_back(v);
        }
        if (!domain) {
            ret(0);
            return true;
        }
        give((void*)CFErrorCreateWithUserInfoKeysAndValues(nullptr, domain, code, ks.data(), vs.data(),
                                                           static_cast<CFIndex>(ks.size())));
        return true;
    }
    if (sym == "_CFAttributedStringGetAttribute") {
        auto as = static_cast<CFAttributedStringRef>(obj(a.u()));
        const uint32_t loc = a.u();
        auto name = static_cast<CFStringRef>(obj(a.u()));
        const uint32_t out = a.u();
        if (!as || !name || static_cast<CFIndex>(loc) >= CFAttributedStringGetLength(as)) {
            ret(0);
            return true;
        }
        CFRange effective{0, 0};
        give(const_cast<void*>(CFAttributedStringGetAttribute(as, loc, name, out ? &effective : nullptr)));
        if (out) putRange(out, effective);
        return true;
    }
    // (formatter, string, &range, numberType, &value). The value is written at
    // the guest's width for its type: long, CFIndex, NSInteger and CGFloat are
    // four bytes here and eight on the host, so those are asked for as the
    // host's 32-bit kinds. See guestNumberWidth, which the rest of the family
    // asks too (foundation_typed_values.mm).
    if (sym == "_CFNumberFormatterGetValueFromString") {
        auto f = static_cast<CFNumberFormatterRef>(obj(a.u()));
        auto str = static_cast<CFStringRef>(obj(a.u()));
        const uint32_t rp = a.u(), type = a.u(), out = a.u();
        CFRange r{0, str ? CFStringGetLength(str) : 0};
        const bool ranged = getRange(rp, &r);
        uint8_t buf[8] = {};
        CFNumberType asked;
        const uint32_t width = guestNumberWidth(type, &asked);
        const Boolean got = f && str && width &&
                            CFNumberFormatterGetValueFromString(f, str, ranged ? &r : nullptr,
                                                                asked, buf);
        if (got && out && memory.regionEnd(out) >= uint64_t(out) + width) memory.writeBytes(out, buf, width);
        if (got && ranged) putRange(rp, r);
        ret(got ? 1 : 0);
        return true;
    }
    if (sym == "_CFDateFormatterCreateDateFromString") {
        a.u();  // allocator
        auto f = static_cast<CFDateFormatterRef>(obj(a.u()));
        auto str = static_cast<CFStringRef>(obj(a.u()));
        const uint32_t rp = a.u();
        CFRange r{0, 0};
        const bool ranged = getRange(rp, &r);
        CFDateRef d = f && str ? CFDateFormatterCreateDateFromString(nullptr, f, str,
                                                                     ranged ? &r : nullptr)
                               : nullptr;
        if (d && ranged) putRange(rp, r);
        give((void*)d);
        return true;
    }
    // (allocator, formatter, string, &range, options): the number a string
    // spells, under the Create Rule, with the range narrowed to what was read.
    if (sym == "_CFNumberFormatterCreateNumberFromString") {
        a.u();  // allocator
        auto f = static_cast<CFNumberFormatterRef>(obj(a.u()));
        auto str = static_cast<CFStringRef>(obj(a.u()));
        const uint32_t rp = a.u();
        const CFOptionFlags options = a.u();
        CFRange r{0, str ? CFStringGetLength(str) : 0};
        const bool ranged = getRange(rp, &r);
        CFNumberRef n = f && str ? CFNumberFormatterCreateNumberFromString(
                                       nullptr, f, str, ranged ? &r : nullptr, options)
                                 : nullptr;
        if (n && ranged) putRange(rp, r);
        give((void*)n);
        return true;
    }
    if (sym == "_CFDateFormatterGetAbsoluteTimeFromString") {
        auto f = static_cast<CFDateFormatterRef>(obj(a.u()));
        auto str = static_cast<CFStringRef>(obj(a.u()));
        const uint32_t rp = a.u(), out = a.u();
        CFRange r{0, 0};
        const bool ranged = getRange(rp, &r);
        CFAbsoluteTime at = 0;
        const Boolean got = f && str &&
                            CFDateFormatterGetAbsoluteTimeFromString(f, str, ranged ? &r : nullptr, &at);
        if (got && out && memory.regionEnd(out) >= uint64_t(out) + 8) memory.writeBytes(out, &at, 8);
        if (got && ranged) putRange(rp, r);
        ret(got ? 1 : 0);
        return true;
    }
    // A notification, posted. The object is the sender's identity, which for
    // the Darwin center is ignored and for the local one is compared, so it
    // goes over as the object it is if it is one and as the guest's own word
    // otherwise -- the same word an observer registered with.
    if (sym == "_CFNotificationCenterPostNotification" ||
        sym == "_CFNotificationCenterPostNotificationWithOptions") {
        auto center = static_cast<CFNotificationCenterRef>(obj(a.u()));
        auto name = static_cast<CFStringRef>(obj(a.u()));
        const uint32_t object = a.u();
        auto info = static_cast<CFDictionaryRef>(obj(a.u()));
        const uint32_t last = a.u();
        const void* sender = object ? (objc.objectFor(object) ? objc.objectFor(object)
                                                              : reinterpret_cast<void*>(uintptr_t(object)))
                                    : nullptr;
        if (center && name) {
            if (sym == "_CFNotificationCenterPostNotification")
                CFNotificationCenterPostNotification(center, name, sender, info, last != 0);
            else
                CFNotificationCenterPostNotificationWithOptions(center, name, sender, info, last);
        }
        return true;
    }
    // (bytes, length): CoreFoundation's own hash, narrowed to the guest's
    // CFHashCode, which is what the guest's CFHashBytes answered.
    if (sym == "_CFHashBytes" || sym == "_CFStringHashCString") {
        const uint32_t p = a.u(), n = a.u();
        if (n && memory.regionEnd(p) < uint64_t(p) + n) { ret(0); return true; }
        using HashFn = CFHashCode (*)(const uint8_t*, CFIndex);
        static const HashFn bytes_fn = (HashFn)dlsym(RTLD_DEFAULT, "CFHashBytes");
        static const HashFn cstr_fn = (HashFn)dlsym(RTLD_DEFAULT, "CFStringHashCString");
        const HashFn fn = sym == "_CFStringHashCString" && cstr_fn ? cstr_fn : bytes_fn;
        ret(fn ? static_cast<uint32_t>(fn(n ? memory.host(p) : nullptr, n)) : 0);
        return true;
    }
    // Memory from an allocator, which here is always the guest's own heap:
    // whatever allocator the guest names, the bytes have to be guest memory,
    // and they come back to the same heap through the same allocator.
    // So an allocator the guest makes is the default one under a name of its
    // own. Its functions are never entered: nothing here allocates through an
    // allocator the guest names (the no-copy constructors above lend the
    // bytes whatever deallocator they are given), and CFAllocatorAllocate on
    // it is the guest heap as on any other. The reference is the guest's to
    // release, as a Create's is.
    if (sym == "_CFAllocatorCreate") {
        ++calls_;
        ret(objc.handleFor((void*)CFRetain(CFAllocatorGetDefault())));
        return true;
    }
    if (sym == "_CFAllocatorAllocate" || sym == "_CFAllocatorReallocate" ||
        sym == "_CFAllocatorDeallocate") {
        // ...but for kCFAllocatorNull, which has no memory to give and takes
        // none back: NULL for either request, and a deallocation is nothing.
        if (objc.isNullAllocator(a.u())) {
            if (sym != "_CFAllocatorDeallocate") ret(0);
            return true;
        }
        LibcBridge& libc = objc.libc();
        if (sym == "_CFAllocatorAllocate") {
            const uint32_t size = a.u();
            ret(size ? libc.heap().alloc(size) : 0);
        } else if (sym == "_CFAllocatorDeallocate") {
            if (const uint32_t p = a.u()) libc.heap().free(p);
        } else {
            // A new size of zero is CoreFoundation's to answer, before any
            // allocator hears of it: the block is deallocated and the answer
            // is NULL -- not libc's realloc, which answers a new block.
            const uint32_t p = a.u(), size = a.u();
            if (!size) {
                if (p) libc.heap().free(p);
                ret(0);
            } else {
                ret(libc.heap().realloc(p, size));
            }
        }
        return true;
    }
    // What the guest's own bundle says of itself, for the reason
    // -[NSBundle infoDictionary] is the bridge's to answer: CoreFoundation
    // folds the keys written for one device into the plain ones for the
    // device this process is on, and the guest may be told it is the other.
    // See ObjCBridge::guestInfoDictionary. Gets, both: the answers are the
    // bridge's. Any other bundle is answered as it was. Here rather than
    // beside CFBundleGetMainBundle so that the macOS harness has them.
    if (sym == "_CFBundleGetInfoDictionary") {
        ++calls_;
        void* bundle = obj(a.u());
        if (bundle && bundle == objc.guestCFBundle()) {
            give(objc.guestInfoDictionary());
        } else {
            give(bundle ? (void*)CFBundleGetInfoDictionary((CFBundleRef)bundle) : nullptr);
        }
        return true;
    }
    if (sym == "_CFBundleGetValueForInfoDictionaryKey") {
        ++calls_;
        void* bundle = obj(a.u());
        void* key = obj(a.u());
        if (bundle && bundle == objc.guestCFBundle()) {
            give(objc.guestInfoValue(key));
        } else {
            give(bundle && key ? (void*)CFBundleGetValueForInfoDictionaryKey(
                                     (CFBundleRef)bundle, (CFStringRef)key)
                               : nullptr);
        }
        return true;
    }
    // The encodings this CoreFoundation converts, as the guest's own array:
    // CFStringEncodings are 32-bit on both sides, ended by the invalid one.
    if (sym == "_CFStringGetListOfAvailableEncodings") {
        // Once per session: this bridge is the session's, and so is the array.
        if (!encodings_) {
            std::vector<uint32_t> words;
            const CFStringEncoding* host = CFStringGetListOfAvailableEncodings();
            for (; host && *host != kCFStringEncodingInvalidId; ++host) words.push_back(*host);
            encodings_ = objc.guestWordList(words, kCFStringEncodingInvalidId);
        }
        ret(encodings_);
        return true;
    }
