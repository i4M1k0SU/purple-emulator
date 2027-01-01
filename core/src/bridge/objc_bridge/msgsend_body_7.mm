// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 7 of 9: sends answered here, from fast enumeration on.
#if TARGET_OS_IPHONE
    // UIKit's own part in a turn the launcher tells of, which a controller of the guest's
    // reaches by its call to super, or by telling a child of its that has no method for it.
    // UIKit's would ask the coordinator for what only its own have.
    if ((cs.more & CachedSel::kLateCase) && !stret && receiver && !object_isClass(receiver)) {
        const bool size = strcmp(sel_name, "viewWillTransitionToSize:withTransitionCoordinator:") == 0;
        if (size || strcmp(sel_name, "willTransitionToTraitCollection:withTransitionCoordinator:") == 0) {
            id const with = (id)objectFor(size ? memory_.read<uint32_t>(cpu.sp()) : cpu.r[3]);
            if ([with isKindOfClass:[Ios32TurnCoordinator class]]) {
                float w, h;
                memcpy(&w, &cpu.r[2], 4);
                memcpy(&h, &cpu.r[3], 4);
                id const traits = size ? nil : (id)objectFor(cpu.r[2]);
                {
                    HostCall out(*this);
                    if (size) [with ios32TellsAsUIKit:receiver size:CGSizeMake(w, h)];
                    else [with ios32TellsAsUIKit:receiver traits:traits];
                }
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
    }
#endif

    // Fast enumeration. The guest hands over a 32-byte NSFastEnumerationState
    // on its stack; Foundation writes 64 bytes into it, straight through the
    // frame around it. The state is kept on this side instead and only the
    // three fields the guest reads are written back, with the object buffer
    // translated from native pointers to handles.
    //
    // A guest's own instance too. One that implements the method itself was
    // sent to its own code further up, so one that arrives here has the
    // framework's: an analytics library's NSMutableDictionary subclass defines
    // -count and -keyEnumerator and inherits the rest. Left to the generic
    // path, the state went over as an ordinary struct, every pointer in it cut
    // to its low 32 bits, and the guest's loop read its mutations pointer from
    // nowhere at launch.
    if (!super && !stret && (cs.flags & CachedSel::kFastEnum)) {
        uint32_t g_state = cpu.r[2];
        uint32_t g_buf = cpu.r[3];
        uint32_t count = memory_.read<uint32_t>(cpu.sp());
        if (count > 4096) count = 4096;

        // The guest zeroes its state before each loop, so a zero there means a
        // fresh enumeration rather than a continuation.
        FastEnumState& fs = fast_enum_[g_state];
        if (memory_.read<uint32_t>(g_state) == 0) {
            if (fs.scratch) libc_.heap().free(fs.scratch);
            fs = FastEnumState{};
        }

        std::vector<id> buf(count ? count : 1);
        auto* hs = reinterpret_cast<NSFastEnumerationState*>(&fs);
        NSUInteger n = [receiver countByEnumeratingWithState:hs
                                                     objects:buf.data()
                                                       count:count];
        // An NSArray ignores the caller's buffer and answers with its whole
        // internal storage: n is the full element count, however small the
        // buffer. The guest brought a 16-slot stack array, so a batch that
        // does not fit goes into a bridge-owned guest allocation and itemsPtr
        // points there instead -- pointing away from the caller's buffer is
        // the fast-enumeration contract, and guest loops already read
        // itemsPtr rather than assuming their own buffer. Returning the full
        // n over a 16-slot buffer is how the options scene hung: 36 touch
        // objects enumerated, slots 16.. read as stack garbage.
        uint32_t items_at = g_buf;
        if (n > count) {
            uint32_t need = 4 * static_cast<uint32_t>(n);
            if (fs.scratch && fs.scratch_cap < need) {
                libc_.heap().free(fs.scratch);
                fs.scratch = 0;
                fs.scratch_cap = 0;
            }
            if (!fs.scratch) {
                fs.scratch = libc_.heap().alloc(need);
                fs.scratch_cap = fs.scratch ? need : 0;
            }
            if (fs.scratch) {
                items_at = fs.scratch;
            } else {
                // Out of guest heap: deliver what fits rather than hand the
                // guest a count it cannot read. Elements are dropped, and
                // loudly -- nothing here can be silent.
                //
                // Loudly, but not for ever. A guest that enumerates a
                // collection once a frame and a heap that has run out are the
                // same situation on the next frame and the one after, so this
                // would be a line per frame for the rest of the run, on top of
                // a host that is already short of memory.
                static uint64_t truncated = 0;
                if (++truncated <= 20) {
                    NSLog(@"ios32: enumerate %s FAILED: no guest memory for %u "
                          @"items, truncating to %u",
                          class_getName(object_getClass(receiver)),
                          static_cast<unsigned>(n), count);
                }
                n = count;
            }
        }
        // A container made with null callbacks hands over the guest's own
        // words, which are not objects to make handles for: a constant
        // string's address in the image came back as a handle to nothing. A
        // word a send put there is a host address, above every guest word,
        // and still becomes its handle.
        const bool words = anyPlainContainers() && (holdsPlainKeys((const void*)receiver) ||
                                                    holdsPlainPointers((const void*)receiver));
        for (NSUInteger i = 0; i < n; ++i) {
            const uintptr_t item = reinterpret_cast<uintptr_t>(hs->itemsPtr[i]);
            memory_.write<uint32_t>(items_at + 4 * static_cast<uint32_t>(i),
                                 words && item <= 0xFFFFFFFFu ? static_cast<uint32_t>(item)
                                                              : handleFor(hs->itemsPtr[i]));
        }
        if (!enum_mutations_) {
            enum_mutations_ = libc_.heap().alloc(4);
            if (enum_mutations_) memory_.write<uint32_t>(enum_mutations_, 0);
        }
        // A sentinel rather than hs->state: the guest never interprets this
        // word, and a collection whose real state is legitimately zero would
        // otherwise look like the start of a new loop every time.
        memory_.write<uint32_t>(g_state, n ? 1u : 0u);
        memory_.write<uint32_t>(g_state + 4, items_at);
        memory_.write<uint32_t>(g_state + 8, enum_mutations_);
        if (n == 0) {
            if (fs.scratch) libc_.heap().free(fs.scratch);
            fast_enum_.erase(g_state);
        }
        // Bounded independently of the message trace: whether an enumeration
        // yields anything decides whether a hit test happens at all, and by the
        // time a tap arrives the trace is long spent.
        static uint32_t enum_reports = 0;
        if (enum_reports < 60) {
            ++enum_reports;
            NSLog(@"ios32: enumerate %s -> %u item(s)",
                  class_getName(object_getClass(receiver)),
                  static_cast<unsigned>(n));
        }

        cpu.r[0] = static_cast<uint32_t>(n);
        cpu.r[1] = 0;
        cpu.pc() = cpu.lr() & ~1u;
        result.handled = true;
        return result;
    }

    // An NSValue carries raw bytes across the boundary, and how many is the one
    // thing neither side ever says out loud: the count is whatever the objCType
    // means, and that is not the same number here as there. A struct of two
    // objects and two integers, {@@II}, is sixteen bytes of the guest's and
    // twenty-four of ours, because each `@` doubles -- so Foundation read eight
    // bytes past the guest's struct on the way in and wrote eight past its
    // sixteen-byte destination on the way out. Where that destination is a
    // stack buffer, what is written over is whatever the frame saved behind it.
    //
    // Both directions go through the same field-by-field rewrite every struct
    // argument already gets. Aggregates only: a bare scalar encoding is
    // NSNumber's, and there `q` is a real long long on both sides rather than
    // the NSInteger it means inside a struct -- which is what flattenMember
    // reads it as, correctly, for the case it exists for.
    if (!super && !stret &&
        (cs.flags & (CachedSel::kValueBytesIn | CachedSel::kValueBytesOut))) {
        const bool inward = (cs.flags & CachedSel::kValueBytesIn) != 0;
        // The constructors are class methods and the accessor is an instance
        // one, so which of the two the receiver has to be is also what tells a
        // guest's own same-named selector apart from Foundation's.
        //
        // One constructor is not a class method: -initWithBytes:objCType:,
        // sent to what +alloc answered. That is Foundation's placeholder, one
        // object for every [NSValue alloc], and only it is answered here --
        // an instance of a subclass a guest wrote has its own initialiser
        // and its own storage, and so has NSNumber's placeholder. Left to the
        // generic path the bytes crossed at the host's width as they did for
        // the class methods: a `^v` was read as eight bytes, the guest's
        // pointer and whatever word the frame kept after it. An engine can key
        // a dictionary of its tables by such a value, made from a local with
        // a saved register beside it; the register differs from one caller
        // to the next, no key is ever found again, and every call its
        // scripts make out to the app is dropped without a word.
        const bool initialiser = inward && strcmp(sel_name, "initWithBytes:objCType:") == 0;
        static Class const placeholder = object_getClass([NSValue alloc]);
        const bool mine =
            (initialiser ? !object_isClass(receiver) && object_getClass(receiver) == placeholder
                         : object_isClass(receiver) == inward) &&
            [(object_isClass(receiver) ? (Class)receiver : object_getClass(receiver))
                isSubclassOfClass:objc_getClass("NSValue")];
        // On the way in the type arrives beside the bytes; on the way out only
        // the object still knows it.
        std::string enc;
        if (mine) {
            enc = inward ? guestString(cpu.r[3])
                         : std::string([(NSValue*)receiver objCType] ?: "");
        }
        // And the encoding itself, asked for by a guest that is going to
        // compare it against its own @encode -- which spells a CGSize
        // `{CGSize=ff}`, where this one says `{CGSize=dd}`. A guest's category
        // on NSValue may answer -CGSizeValue with CGSizeZero unless the two
        // match, so every size its archive held comes out as none. The
        // framework's own structs are answered in the guest's spelling; the
        // bytes behind them already cross at the guest's width (below), so the
        // answer is the truth about what -getValue: will write.
        if (mine && strcmp(sel_name, "objCType") == 0) {
            const std::string narrow = narrowFrameworkStructs(enc);
            if (narrow != enc) {
                ++messages_;
                returnToGuest(interpreter, guestCString(narrow.c_str()));
                result.handled = true;
                return result;
            }
        }
        // A bare scalar's -getValue: writes the width of its letter, which is
        // the same on both sides: `l` and `L` are a 32-bit quantity in an
        // encoding here too, clang spelling a 64-bit long `q`, and a CGFloat
        // or an NSInteger is a number's own `f`, `d`, `i` or `q`. So what a
        // number writes is the guest's width once the number is of the
        // guest's type -- a guest's +numberWithInteger: makes an `i`, as a
        // device's does (see the arm below), where it made a `q` and eight
        // bytes went into the guest's four -- and a number this side made
        // writes the width of what it was made of, eight for a property
        // list's integer on a device too. Written here rather than by
        // Foundation through the guest's address, so that no more is written
        // than is mapped there, or than -getValue:size: was given room for.
        const char scalar = mine && !inward && enc.size() == 1 ? enc[0] : 0;
        uint32_t scalar_width = 0;
        switch (scalar) {
            case 'c': case 'C': case 'B': scalar_width = 1; break;
            case 's': case 'S': scalar_width = 2; break;
            case 'i': case 'I': case 'l': case 'L': case 'f': scalar_width = 4; break;
            case 'q': case 'Q': case 'd': scalar_width = 8; break;
            default: break;
        }
        if (scalar_width && strcmp(sel_name, "objCType") != 0) {
            const uint32_t buf = cpu.r[2];
            const uint32_t end = buf ? memory_.regionEnd(buf) : 0;
            const uint32_t room = end > buf ? std::min(scalar_width, end - buf) : 0;
            uint8_t native[16] = {};
            [(NSValue*)receiver getValue:native];
            uint32_t want = room;
            if (strcmp(sel_name, "getValue:size:") == 0) want = std::min(want, cpu.r[3]);
            memory_.writeBytes(buf, native, want);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
        // A guest's @encode names a CGPoint `{CGPoint=ff}`, and a value made
        // under that type gave the frameworks eight bytes for the sixteen
        // their -CGPointValue reads: it is made of today's, as the
        // frameworks' own are, and the guest is told its own spelling above.
        if (inward) enc = widenFrameworkStructs(std::move(enc));
        std::vector<Field> fields;
        const char* p = enc.c_str();
        const bool aggregate = mine && strcmp(sel_name, "objCType") != 0 &&
                               (*p == '{' || *p == '(' || *p == '[');
        // A bare pointer is narrower too. +valueWithPointer: keeps the guest's
        // address, and -getValue: wrote it back as eight bytes: given a
        // four-byte local, the other four land on the register saved beside it,
        // and the caller goes on with `this` at 0. An object is left to the
        // generic path -- its four bytes are a handle, which is not what
        // widening a word makes of it. The address it keeps is the one the
        // '^' argument made, base + word, and the four bytes are the word
        // (nativeStructToGuest).
        const bool pointer = mine && strcmp(sel_name, "objCType") != 0 &&
                             (*p == '^' || *p == '*');
        const bool laid_out =
            (aggregate && valueFields(enc, fields)) ||
            (pointer && flattenMember(p, fields, false) && fields.size() == 1);
        // An aggregate the flattener cannot describe -- a bitfield, a union no
        // member is the whole of -- falls through to the generic path, which is
        // this bug with nothing done about it. Silent, and the symptom is a
        // frame that returns wrong, so name the encoding once rather than leave
        // the next one to be found from the far end again.
        if (aggregate && !laid_out) {
            static std::set<std::string> unlaid;
            if (unlaid.insert(enc).second) {
                NSLog(@"ios32: NSValue payload %s cannot be laid out; its bytes "
                      @"cross at the host's width", enc.c_str());
            }
        }
        if (laid_out) {
            const uint32_t gsize = guestStructSize(fields);
            std::vector<uint8_t> gbuf(gsize + 4, 0);
            std::vector<uint8_t> nbuf(nativeStructSize(fields) + 8, 0);
            // Bounded by the region the guest's pointer lands in, the same way
            // a counted collection's element array is: an encoding is a claim
            // about a type, not a promise about how much memory was set aside
            // for it -- and being wrong about that is the whole of this bug.
            const uint32_t buf = cpu.r[2];
            const uint32_t end = buf ? memory_.regionEnd(buf) : 0;
            const uint32_t room = end > buf ? std::min(gsize, end - buf) : 0;
            if (inward) {
                memcpy(gbuf.data(), memory_.host(buf), room);
                guestStructToNative(fields, gbuf.data(), nbuf.data());
                NSValue* made = [NSValue valueWithBytes:nbuf.data() objCType:enc.c_str()];
                // An initialiser's answer is its caller's own, as a counted
                // collection's is below; see msgSend, which writes that down.
                // The placeholder it was sent to is nobody's to release.
                if (initialiser) [made retain];
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)made));
                result.handled = true;
                return result;
            }
            [(NSValue*)receiver getValue:nbuf.data()];
            nativeStructToGuest(memory_, fields, nbuf.data(), gbuf.data());
            // getValue:size: is the caller saying how much room it has;
            // getValue: is Foundation promising to write the whole of it.
            uint32_t want = room;
            if (strcmp(sel_name, "getValue:size:") == 0) {
                want = std::min(want, cpu.r[3]);
            }
            memory_.writeBytes(buf, gbuf.data(), want);
            ++messages_;
            // Nothing is returned, so r0 is left as the generic path leaves it
            // for a void method: alone.
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }

    // NSNumber's constructors whose number is not the one this side would
    // make, measured on an iPhone 5 on iOS 9. An NSInteger and a long are an
    // int in the guest, and 32-bit Foundation makes them SInt32s: -objCType
    // "i", CFNumberGetType 3, CFNumberGetByteSize 4, where this side's are
    // SInt64s, "q", 4 and 8, and a guest that sized a buffer by its own
    // @encode(NSInteger) had eight bytes written into it by -getValue:. An
    // unsigned char is an SInt16 there, "s" -- an SInt8 cannot hold 200 --
    // except a value of 12 or less, which CoreFoundation answers out of its
    // cache of small numbers, made as SInt32s: 7 is an "i" and 200 an "s" on
    // the device (NSNumber.numberWithUnsignedChar:7,
    // fw.foundation.NSNumber.description:uchar200). A long long is a "q"
    // there as here, and is made on the heap so that handleFor, which hands
    // the guest a tagged 64-bit integer an int holds as an int (the
    // constructors of an unsigned int, an unsigned long, an NSUInteger and an
    // unsigned long long are "i" on the device for a value that fits), leaves
    // it a long long. Only to NSNumber itself and to what +[NSNumber alloc]
    // answers: a subclass makes what it makes -- NSDecimalNumber a decimal --
    // and a guest's own has its own.
    if (!super && !stret && (cs.more & CachedSel::kLateCase) &&
        (strcmp(sel_name, "numberWithInteger:") == 0 || strcmp(sel_name, "numberWithLong:") == 0 ||
         strcmp(sel_name, "initWithInteger:") == 0 || strcmp(sel_name, "initWithLong:") == 0 ||
         strcmp(sel_name, "numberWithUnsignedChar:") == 0 ||
         strcmp(sel_name, "initWithUnsignedChar:") == 0 ||
         strcmp(sel_name, "numberWithLongLong:") == 0 || strcmp(sel_name, "initWithLongLong:") == 0)) {
        static Class const number_class = objc_getClass("NSNumber");
        static Class const number_placeholder = object_getClass([NSNumber alloc]);
        const bool initialiser = sel_name[0] == 'i';
        if (initialiser ? !object_isClass(receiver) && object_getClass(receiver) == number_placeholder
                        : receiver == (id)number_class) {
            id number = nil;
            if (strstr(sel_name, "LongLong")) {
                const int64_t value =
                    static_cast<int64_t>(static_cast<uint64_t>(cpu.r[2]) | (static_cast<uint64_t>(cpu.r[3]) << 32));
                // Made with an allocator of its own, which CoreFoundation
                // does not make a tagged number with.
                number = (id)CFNumberCreate(kCFAllocatorMalloc, kCFNumberSInt64Type, &value);
            } else if (strstr(sel_name, "UnsignedChar") && (cpu.r[2] & 0xffu) > 12) {
                const int16_t value = static_cast<int16_t>(cpu.r[2] & 0xffu);
                number = (id)CFNumberCreate(nullptr, kCFNumberSInt16Type, &value);
            } else {
                const int32_t value = strstr(sel_name, "UnsignedChar")
                                          ? static_cast<int32_t>(cpu.r[2] & 0xffu)
                                          : static_cast<int32_t>(cpu.r[2]);
                number = (id)CFNumberCreate(nullptr, kCFNumberSInt32Type, &value);
            }
            // The initialiser's answer is its caller's own, as -initWithBytes:
            // objCType:'s is above; the placeholder it was sent to is nobody's.
            if (!initialiser) [number autorelease];
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)number));
            result.handled = true;
            return result;
        }
    }

    // -[NSNumber descriptionWithLocale:] of an unsigned long long above
    // LLONG_MAX, written as iOS 9 wrote it: the signed long long of the same
    // bits, "-1" for ULLONG_MAX in fr_FR on the iPhone 5
    // (fw.foundation.NSNumber.description:ULLONG_MAX), where today's writes the
    // unsigned number. With a locale only; -description is the unsigned
    // number on both. The class is read without a send: the receiver may be
    // the guest's.
    if (!super && !stret && (cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "descriptionWithLocale:") == 0 && !object_isClass(receiver)) {
        const uintptr_t raw = reinterpret_cast<uintptr_t>(receiver);
        const void* rc = (raw >> 63) ? (const void*)object_getClass(receiver) : receiverNativeClass();
        id locale = (id)objectFor(cpu.r[2]);
        if (rc && locale && classDescendsFrom(rc, objc_getClass("NSNumber")) &&
            !classDescendsFrom(rc, objc_getClass("NSDecimalNumber")) &&
            ios32::frameworkMethodsOfKind(receiver, objc_getClass("NSNumber"),
                                          {@selector(objCType), @selector(unsignedLongLongValue)})) {
            const char* type = [(NSNumber*)receiver objCType];
            const unsigned long long v = [(NSNumber*)receiver unsignedLongLongValue];
            if (type && type[0] == 'Q' && v > static_cast<unsigned long long>(LLONG_MAX)) {
                NSNumber* as_signed = [NSNumber numberWithLongLong:static_cast<long long>(v)];
                NSString* said = ios32::eraNumberText([as_signed descriptionWithLocale:locale]);
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)said));
                result.handled = true;
                return result;
            }
        }
    }

    // NSURL made of a string iOS 9's parser refused: nil, as it was on the
    // iPhone 5 for "http://example.com/a b", "not a url", "http://host/%zz" and
    // a host and a path in Japanese (fw.foundation.NSURL.URLWithString:*). Since iOS 17
    // Foundation answers an app linked on it -- this launcher -- with the
    // string percent- and IDNA-encoded into a URL instead, and a guest that
    // asked whether its string was a URL was told yes. CFURLCreateWithString
    // is the parser NSURL was built on and still refuses them; a string it
    // takes is sent on as before, so every URL that was one is made by the
    // same call as ever. The four string forms, to NSURL itself and to what
    // +[NSURL alloc] answers; an initialiser that answers nil lets go of its
    // receiver, as Foundation's does.
    if (!super && !stret && (cs.more & CachedSel::kLateCase) &&
        (strcmp(sel_name, "URLWithString:") == 0 || strcmp(sel_name, "initWithString:") == 0 ||
         strcmp(sel_name, "URLWithString:relativeToURL:") == 0 ||
         strcmp(sel_name, "initWithString:relativeToURL:") == 0)) {
        static Class const url_class = objc_getClass("NSURL");
        const bool initialiser = sel_name[0] == 'i';
        if (initialiser ? !object_isClass(receiver) && object_getClass(receiver) == url_class
                        : receiver == (id)url_class) {
            id string = (id)objectFor(cpu.r[2]);
            id base = strstr(sel_name, "relativeToURL:") ? (id)objectFor(cpu.r[3]) : nil;
            // Asked of the class, not sent: either may be the guest's.
            if (ios32::objectOfKind(string, NSString.class) &&
                (!base || ios32::objectOfKind(base, NSURL.class))) {
                CFURLRef parsed = CFURLCreateWithString(nullptr, (CFStringRef)string, (CFURLRef)base);
                if (parsed) {
                    CFRelease(parsed);
                } else {
                    if (initialiser) [receiver release];
                    ++messages_;
                    returnToGuest(interpreter, 0u);
                    result.handled = true;
                    return result;
                }
            }
        }
    }

    // +[NSJSONSerialization dataWithJSONObject:options:error:], with each real
    // written as iOS 9 wrote it: the number's description, 0.1 and not
    // 0.10000000000000001. See eraJSONData. A write the host refuses or raises
    // for goes on the ordinary way, which refuses and raises as it did.
    if (!super && !stret && (cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "dataWithJSONObject:options:error:") == 0 &&
        receiver == (id)objc_getClass("NSJSONSerialization")) {
        if (NSData* written = eraJSONData((id)objectFor(cpu.r[2]), cpu.r[3])) {
            ++messages_;
            // Not an owned answer; see msgSend.
            returnToGuest(interpreter, handleFor((void*)written));
            result.handled = true;
            return result;
        }
    }

    // The sample rates of the guest's audio session through AVAudioSession,
    // answered as the C API's 'chsr' and 'hwsr' are, out of the audio
    // bridge: -sampleRate is the rate an iPhone 5 on iOS 9 runs its hardware
    // at for the guest's session and its preference (AudioBridge::
    // guestSessionRate), where the host's session answered with the rate the
    // phone the launcher runs on chose; and a preference is remembered, to be
    // read back and to move that rate, and goes no further -- the host
    // session's preferences are the launcher's, as they are for the C API.
    // The I/O buffer likewise, which is how much the hardware takes at a time
    // and so how much a render callback is asked for (guestIoFrames).
    // The names iOS 6 gave them and the ones of iOS 3 they replaced, which a
    // game of iOS 4 sends. Only AVAudioSession's own: a guest's category or
    // exchange is sent the message. A rate is a double, in r2 and r3 on its
    // way in and in r0 and r1 on its way out.
    if (!super && !stret && (cs.more & CachedSel::kLateCase) &&
        (strcmp(sel_name, "sampleRate") == 0 || strcmp(sel_name, "currentHardwareSampleRate") == 0 ||
         strcmp(sel_name, "preferredSampleRate") == 0 ||
         strcmp(sel_name, "preferredHardwareSampleRate") == 0 ||
         strcmp(sel_name, "setPreferredSampleRate:error:") == 0 ||
         strcmp(sel_name, "setPreferredHardwareSampleRate:error:") == 0 ||
         strcmp(sel_name, "IOBufferDuration") == 0 || strcmp(sel_name, "preferredIOBufferDuration") == 0 ||
         strcmp(sel_name, "setPreferredIOBufferDuration:error:") == 0) &&
        !object_isClass(receiver) &&
        classDescendsFrom(receiverNativeClass(), objc_getClass("AVAudioSession")) &&
        !guestImplements((void*)receiver, sel_name)) {
        ++messages_;
        const bool io = strstr(sel_name, "IOBufferDuration") != nullptr;
        if (strchr(sel_name, ':')) {
            const uint64_t bits = static_cast<uint64_t>(cpu.r[2]) | (static_cast<uint64_t>(cpu.r[3]) << 32);
            double value;
            memcpy(&value, &bits, sizeof value);
            if (io) audio_.preferGuestIoDuration(value);
            else audio_.preferGuestRate(value);
            returnToGuest(interpreter, 1u);  // YES, and the error left as it was
        } else {
            const bool preferred = sel_name[0] == 'p';
            const double value = io ? (preferred ? audio_.guestPreferredIoDuration() : audio_.guestIoDuration())
                                    : (preferred ? audio_.guestPreferredRate() : audio_.guestSessionRate());
            uint64_t bits;
            memcpy(&bits, &value, sizeof bits);
            cpu.r[1] = static_cast<uint32_t>(bits >> 32);
            returnToGuest(interpreter, static_cast<uint32_t>(bits));
        }
        result.handled = true;
        return result;
    }

    // A guest's -valueForKey: of a CGFloat property of a framework's object:
    // key-value coding boxes the getter's answer as the getter's type, which
    // is a double here and a float on a device -- a view's alpha is "f",
    // CFNumberGetType 5 and 4 bytes on an iPhone 5 on iOS 9, and "d", 6 and 8
    // here. The getter is the key's own name, its return `d` here, and the
    // guest's reading of it -- the table by class, or the lists for a name the
    // table does not have -- a CGFloat and not a real double; then the double
    // is handed over as a float. An integer property needs nothing here: an
    // NSInteger's number is narrowed by handleFor.
    if (!super && !stret && (cs.more & CachedSel::kLateCase) && strcmp(sel_name, "valueForKey:") == 0 &&
        !(reinterpret_cast<const uint8_t*>(receiver) >= memory_.base() &&
          reinterpret_cast<const uint8_t*>(receiver) < memory_.base() + GuestMemory::kAddressSpace) &&
        messageable((const void*)receiver) && !object_isClass(receiver)) {
        id key = (id)objectFor(cpu.r[2]);
        SEL getter = [key isKindOfClass:[NSString class]] ? NSSelectorFromString((NSString*)key) : nullptr;
        Method m = getter ? class_getInstanceMethod(object_getClass(receiver), getter) : nullptr;
        char ret = 0;
        if (m) method_getReturnType(m, &ret, 1);
        bool cgfloat = ret == 'd';
        if (cgfloat) {
            const auto* w = static_cast<const GuestWidths*>(
                guestWidthsFor((const void*)object_getClass(receiver), (const void*)getter, sel_getName(getter), nullptr));
            cgfloat = w ? w->guest[0] == 'f' : !selectorReturnsRealDouble(sel_getName(getter));
        }
        if (cgfloat) {
            id value = [receiver valueForKey:key];
            if ([value isKindOfClass:[NSNumber class]] &&
                CFNumberGetType((CFNumberRef)value) == kCFNumberFloat64Type) {
                const float f = [value floatValue];
                value = [(id)CFNumberCreate(nullptr, kCFNumberFloat32Type, &f) autorelease];
            }
            ++messages_;
            returnToGuest(interpreter, value ? handleFor((void*)value) : 0);
            result.handled = true;
            return result;
        }
    }

    // Counted collection constructors. The encoding describes these perfectly
    // well and that is the trouble: it says the argument is a pointer, so the
    // generic path hands Foundation the guest's own array of 32-bit tokens and
    // it retains them as if they were objects. Every element has to be looked
    // up on this side first.
    if (!super && !stret && (cs.flags & CachedSel::kCountedCollection)) {
        const bool keyed = strstr(sel_name, "forKeys:") != nullptr;
        const uint32_t g_objects = cpu.r[2];
        const uint32_t g_keys = keyed ? cpu.r[3] : 0;
        uint32_t n = keyed ? memory_.read<uint32_t>(cpu.sp()) : cpu.r[3];
        // Bounded by the region the pointer lands in, because a count the guest
        // worked out itself is not a promise about how much memory it owns.
        auto span = [&](uint32_t base) -> uint32_t {
            if (!base) return 0;
            uint32_t end = memory_.regionEnd(base);
            return end > base ? (end - base) / 4 : 0;
        };
        n = std::min(n, span(g_objects));
        if (keyed) n = std::min(n, span(g_keys));
        std::vector<id> objects, keys;
        objects.reserve(n);
        for (uint32_t i = 0; i < n; ++i) {
            id o = (id)objectOrBlockFor(memory_.read<uint32_t>(g_objects + i * 4));
            id k = keyed ? (id)objectFor(memory_.read<uint32_t>(g_keys + i * 4)) : nil;
            // A nil in the middle is what Foundation raises on, and the raise
            // names the index rather than the guest, so the element is dropped
            // instead -- a collection one short beats no collection at all.
            if (!o || (keyed && !k)) continue;
            objects.push_back(o);
            if (keyed) keys.push_back(k);
        }
        Class recv_cls = object_isClass(receiver) ? (Class)receiver
                                                  : object_getClass(receiver);
        const bool init = strncmp(sel_name, "init", 4) == 0;
        auto mutable_kind = [&](const char* name) {
            return init || [recv_cls isSubclassOfClass:objc_getClass(name)];
        };
        id built = init ? listMadeByItsAllocation(receiver, belongsToTheGuest(receiver), objects,
                                                  keyed ? &keys : nullptr)
                        : nil;
        const bool made = built != nil;
        if (made) {
            // By what +alloc answered, which has become it.
        } else if (keyed) {
            NSDictionary* d = [NSDictionary dictionaryWithObjects:objects.data()
                                                          forKeys:keys.data()
                                                            count:objects.size()];
            built = mutable_kind("NSMutableDictionary") ? [[d mutableCopy] autorelease] : d;
        } else if (strncmp(sel_name, "set", 3) == 0 ||
                   [recv_cls isSubclassOfClass:objc_getClass("NSSet")]) {
            // -initWithObjects:count: is spelled the same for both, so the
            // receiver is the only thing that says which was meant.
            NSSet* s = [NSSet setWithObjects:objects.data() count:objects.size()];
            built = mutable_kind("NSMutableSet") ? [[s mutableCopy] autorelease] : s;
        } else {
            NSArray* v = [NSArray arrayWithObjects:objects.data() count:objects.size()];
            built = mutable_kind("NSMutableArray") ? [[v mutableCopy] autorelease] : v;
        }
        // An initialiser's answer is its caller's own; see msgSend, which
        // writes that down.
        if (init && !made) [built retain];
        ++messages_;
        returnToGuest(interpreter, handleFor((void*)built));
        result.handled = true;
        return result;
    }

    // The dialogue initialisers whose button list runs past what the encoding
    // describes.
    //
    // Each ends in a nil-terminated list of titles, and the encoding names only
    // the first -- so a generic send hands the shim its declared arguments and
    // leaves the rest in the guest's frame. What that
    // costs is not a missing button but a wrong index. A photo prompt is built
    // Cancel / Take Photo / Choose Existing Photo, and its delegate reads 0 as
    // Take Photo, 1 as Choose Existing and anything else as cancelled; drop the
    // third title and index 1 is the cancel button, so Cancel opened the photo
    // library.
    //
    // Read here rather than in the shim, which is the whole difference: this
    // side of the call sp still points at the guest's own outgoing arguments,
    // where a va_list walked from inside the shim would be walking the host's
    // stack. Handed over through a counted twin of the same selector, whose
    // last argument is an array.
    //
    // Only where the implementation a plain send would reach is the shim's
    // own. A guest class that happens to declare one of these names, and a
    // guest subclass that overrides it -- which is a thing a guest is entitled
    // to do, see Ios32AlertView -- are dispatched exactly as they always were.
    if (!super && !stret && (cs.flags & CachedSel::kVariadicButtons)) {
        static const struct {
            const char* variadic;
            const char* counted;
            // The declared object arguments in front of the list.
            uint32_t fixed;
        } kButtonLists[] = {
            {"initWithTitle:message:delegate:cancelButtonTitle:otherButtonTitles:",
             "ios32InitWithTitle:message:delegate:cancelButtonTitle:"
             "otherButtonTitles:", 4},
            {"initWithTitle:delegate:cancelButtonTitle:destructiveButtonTitle:"
             "otherButtonTitles:",
             "ios32InitWithTitle:delegate:cancelButtonTitle:destructiveButtonTitle:"
             "otherButtonTitles:", 4},
            // UIAlertView's initialiser from the SDK's betas, which iPhone OS 2
            // still answered: a default button as well as a cancel one, so five
            // in front of the list. A guest can build its alerts with it from a
            // -didMoveToSuperview, and as an unknown selector it ended that
            // method and whatever the guest set up after it there.
            {"initWithTitle:message:delegate:defaultButton:cancelButton:otherButtons:",
             "ios32InitWithTitle:message:delegate:defaultButton:cancelButton:"
             "otherButtons:", 5},
        };
        SEL counted = nullptr;
        uint32_t nfixed = 0;
        for (const auto& pair : kButtonLists) {
            if (strcmp(sel_name, pair.variadic) != 0) continue;
            counted = sel_registerName(pair.counted);
            nfixed = pair.fixed;
            break;
        }
        Class shim = counted ? object_getClass(receiver) : nil;
        if (counted && [(id)receiver respondsToSelector:counted] &&
            class_getMethodImplementation(shim, sel) == method_getImplementation(m)) {
            // The declared arguments before the list, all objects: r2, r3 and
            // then the guest's outgoing area. The list itself starts at the
            // word after them and runs to the terminating nil.
            id fixed[5] = {};
            for (uint32_t i = 0; i < nfixed; ++i) {
                uint32_t w = i + 2 < 4 ? cpu.r[i + 2]
                                       : memory_.read<uint32_t>(cpu.sp() + (i - 2) * 4);
                fixed[i] = (id)objectFor(w);
            }
            NSMutableArray* others = [NSMutableArray array];
            const uint32_t list = cpu.sp() + (nfixed - 2) * 4;
            for (uint32_t i = 0; i < 512; ++i) {
                uint32_t w = memory_.read<uint32_t>(list + i * 4);
                if (!w) break;
                id title = (id)objectFor(w);
                if (!title) break;
                [others addObject:title];
            }
            // The arguments by pointer: a block cannot take an array, and
            // it never runs after this frame has returned (see
            // runOnMainThread, which runs it exactly once, before it does).
            id* const args = fixed;
            id (^make)(void) = ^id {
                return nfixed == 5
                    ? ((id (*)(id, SEL, id, id, id, id, id, id))objc_msgSend)(
                          receiver, counted, args[0], args[1], args[2], args[3],
                          args[4], (id)others)
                    : ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                          receiver, counted, args[0], args[1], args[2], args[3],
                          (id)others);
            };
            id built = nil;
#if TARGET_OS_IPHONE
            // On the main thread, as the ffi path makes every send to a view
            // from a thread of the guest's own (see mainThreadOnlyReceiver):
            // the stand-ins are views, and the initialiser makes the era's
            // labels and buttons in them. A guest that raises an alert from
            // the thread its download runs on sends exactly this. Made there
            // whole rather than retried after a refusal, because making views
            // off the main thread is not refused: it succeeds and fails later,
            // in Core Animation's commit, where nothing here can catch it. Not
            // from inside a draw callback this thread is running itself, as on
            // the ffi path; see t_own_draw_callback.
            if (![NSThread isMainThread] && !insideOwnDrawCallback() &&
                mainThreadOnlyReceiver(receiver)) {
                __block id made = nil;
                __block NSException* from_main = nil;
                noteMainThreadHop(receiver, sel_name);
                runOnMainThread(^{
                    @try {
                        made = make();
                    } @catch (NSException* e) {
                        from_main = [e retain];
                    }
                });
                // Raised here, where it would have been raised had the send
                // been made on this thread. An initialiser's answer is its
                // caller's to own, so nothing it made went into the main
                // queue's pool.
                if (from_main) @throw [from_main autorelease];
                built = made;
            } else
#endif
            {
                built = make();
            }
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)built));
            result.handled = true;
            return result;
        }
    }

    // A container made with null callbacks, asked about a member or a key.
    // What it holds is the guest's own words, put there by the C functions,
    // and the marshalling below would look for the host object each word
    // names: see plainContainerSend, which answers by the word where the
    // container has it and declines otherwise. One load says whether any
    // such container exists at all, so a guest that has made none is asked
    // nothing more.
    if ((cs.more & CachedSel::kPlainContainerAsk) && !super && !stret && receiver &&
        anyPlainContainers()) {
        uint32_t word = 0;
        if (plainContainerSend((const void*)receiver, cs.name, cpu.r[2], cpu.r[3], &word)) {
            ++messages_;
            returnToGuest(interpreter, word);
            result.handled = true;
            return result;
        }
    }

    // What goes *into* a host collection has to be an object.
    //
    // Handing a non-object to a send is named and allowed everywhere else --
    // see the note at the marshalling, and the container that really did want
    // plain pointers -- but a collection is different in one way that
    // matters: it keeps what it is given, and the crash comes later, from
    // whoever hashes or describes it. A guest puts a word that was never an
    // object into an attributes dictionary, measures a string with it, and
    // CFHash walks the key inside __NSValidateCoreTextAttributes -- a stack
    // with nothing in it that names the send that stored the landmine.
    //
    // A word that is the guest's own is boxed and kept; only a word that
    // could not be an address at all is refused.
    //
    // Two wrong answers were tried first and both are written here because
    // they bound the right one.
    //
    // Failing the send was the first. A failed send is something the guest
    // survives, went the reasoning. That stopped being true where the Facebook
    // SDK stores one of these while the app is still inside
    // -application:didFinishLaunchingWithOptions:, so the refusal took the
    // launch delegate with it -- and what did not run after that line was the
    // call that gives Unity its WWW request provider. Much later Unity asks a
    // provider it was never given whether it conforms, asserts, raises out of
    // the display link, and the guest spends the rest of the run saying
    // "PlayerLoop called recursively!". Nothing in that chain names the
    // dictionary.
    //
    // Dropping the store was the second, and it is worse. These selectors
    // return nothing, so the caller cannot be told -- but the guest was never
    // asking to be told. It was asking to read the value back. The Facebook
    // SDK does exactly that on the next line and dereferences the nil it gets:
    // "died: ... touching 0", one line after "not stored".
    //
    // So it is kept. A stand-in for a guest address is a thing this bridge
    // already has -- Ios32OpaqueSwiftObject, which carries the address and
    // nothing else, and which handleFor turns back into that address on the
    // way to the guest, so the value the guest reads out is the value it put
    // in. To the collection it is an ordinary NSObject: hashed and compared by
    // identity, which is what a raw pointer wants anyway, and copyable, which
    // is what a dictionary does to a key.
    //
    // A word that is not a guest address is still refused outright, because
    // there is nothing to stand for: the word was never a pointer, and the
    // crash it was heading for was CFHash walking it inside
    // __NSValidateCoreTextAttributes with nothing on the stack to say who had
    // stored it.
    //
    // Except where the container was asked for as one that holds plain
    // pointers, which is the one case where "it keeps what it is given" is not
    // true of it: a CFMutableArray made with null callbacks retains nothing,
    // releases nothing, hashes nothing and describes nothing, so a member that
    // is not an object is never messaged and there is no later crash to
    // prevent. A guest can keep its data as one C array of records and
    // put `&records[i]` into such an array to order them -- deliberate,
    // ordinary, and what the callbacks argument is for. Refusing it fails a
    // send on the first record, and a failed send on the
    // guest's own thread is the end of the guest. The member goes through the
    // marshalling below as the word it is, named there and handed over, and
    // comes back out of -objectAtIndex: as the same guest address it went in
    // as.
    //
    // Asked last of the four tests, because it takes a lock and the three
    // before it are a class walk and a strcmp against five names: a send that
    // is not one of those never reaches it, which is all but a handful.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && receiver && !object_isClass(receiver)) {
        static Class array_c = objc_getClass("NSArray");
        static Class dict_c = objc_getClass("NSDictionary");
        static Class set_c = objc_getClass("NSSet");
        // The names before the class. Which words must be objects is a
        // question about the selector and two registers, and none of the five
        // is nearly every send; what the receiver is means reading its isa,
        // which for a framework's object is a trap into the kernel. Asked in
        // the other order, every send that reached here paid that trap to
        // learn it had no word to check.
        uint32_t must[2] = {0, 0};
        if (!strcmp(sel_name, "setObject:forKey:") ||
            !strcmp(sel_name, "setObject:forKeyedSubscript:")) {
            must[0] = cpu.r[2];
            must[1] = cpu.r[3];
        } else if (!strcmp(sel_name, "addObject:") ||
                   !strcmp(sel_name, "insertObject:atIndex:")) {
            must[0] = cpu.r[2];
        } else if (!strcmp(sel_name, "replaceObjectAtIndex:withObject:")) {
            must[0] = cpu.r[3];
        }
        const void* rc = must[0] || must[1] ? nativeClassOf(receiver) : nullptr;
        if (classDescendsFrom(rc, array_c) || classDescendsFrom(rc, dict_c) ||
            classDescendsFrom(rc, set_c)) {
            if ((must[0] || must[1]) && holdsPlainPointers(receiver)) {
                must[0] = 0;
                // An array has no keys, and a dictionary's are its other side.
                if (!classDescendsFrom(rc, dict_c) || holdsPlainKeys(receiver)) must[1] = 0;
            } else if (must[1] && holdsPlainKeys(receiver)) {
                must[1] = 0;
            }
            // What each of the two words must become, or nil for "as it is".
            id boxed[2] = {nil, nil};
            for (int i = 0; i < 2; ++i) {
                const uint32_t w = must[i];
                if (!w) continue;
                id o = (id)objectFor(w);
                if (o && messageable(o)) continue;
                // Said once per call site. A guest that does this once in a
                // loop does it every time round, and the address on its own
                // leads nowhere -- where it was called from is what leads back
                // to the code that made it.
                static std::mutex said_lock;
                static std::set<uint32_t> said;
                const uint32_t from = cpu.r[14] & ~1u;
                const bool guest_word = memory_.isMapped(w);
                {
                    std::lock_guard<std::mutex> held(said_lock);
                    if (said.insert(from).second) {
                        NSLog(@"ios32: [%s %s] from %#x was given %#x, which "
                              @"is not an object; %s",
                              class_getName(receiver_class), sel_name, from, w,
                              guest_word ? "kept as the guest's own address"
                                         : "refused");
                    }
                }
                if (!guest_word) {
                    result.error = std::string(sel_name) +
                                   ": what it was given is not an object";
                    return result;
                }
                boxed[i] = (id)swiftProxyFor(w, [Ios32OpaqueSwiftObject class]);
                // A heap block of the guest's that this side counts is kept
                // alive by the box as the collection's retain keeps it on a
                // device: one reference, held for the session, as the box is
                // (see block_counts.mm). Without it the guest's last release
                // gives the copy back under the collection.
                if (boxed[i] && isCountedGuestBlock(w)) retainGuestBlock(w);
                if (!boxed[i]) {
                    result.error = std::string(sel_name) +
                                   ": what it was given is not an object";
                    return result;
                }
            }
            if (boxed[0] || boxed[1]) {
                // Sent here rather than through the marshalling below, because
                // the box has to go in the word's place and the marshalling
                // reads the word. All four shapes are known exactly -- that is
                // what picked `must` out in the first place -- and all four
                // return nothing.
                auto arg = [&](int i, uint32_t w) -> id {
                    return boxed[i] ? boxed[i] : (id)objectFor(w);
                };
                SEL s = sel_registerName(sel_name);
                using Send2 = void (*)(id, SEL, id, id);
                using Send1 = void (*)(id, SEL, id);
                using SendOI = void (*)(id, SEL, id, NSUInteger);
                using SendIO = void (*)(id, SEL, NSUInteger, id);
                if (!strcmp(sel_name, "insertObject:atIndex:")) {
                    ((SendOI)objc_msgSend)(receiver, s, arg(0, must[0]),
                                           (NSUInteger)cpu.r[3]);
                } else if (!strcmp(sel_name, "replaceObjectAtIndex:withObject:")) {
                    ((SendIO)objc_msgSend)(receiver, s, (NSUInteger)cpu.r[2],
                                           arg(0, must[0]));
                } else if (!strcmp(sel_name, "addObject:")) {
                    ((Send1)objc_msgSend)(receiver, s, arg(0, must[0]));
                } else {
                    ((Send2)objc_msgSend)(receiver, s, arg(0, must[0]),
                                          arg(1, must[1]));
                }
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
    }

    // An attributes dictionary rebuilt from what the host can actually hold.
    //
    // CoreText validates the keys it is given by hashing each against a set
    // of the ones it knows, and a guest can put anything in a dictionary it
    // built itself -- including words that were never objects, which arrive
    // here as pointers into the guest's own memory. The crash is inside
    // __NSValidateCoreTextAttributes, several frames past anything that could
    // name the dictionary, and it takes the launcher with it.
    //
    // Rebuilt rather than refused, for the same reason the preference store
    // rebuilds: a label with one unreadable attribute still has a string to
    // measure, and the alternative is a session that has stopped.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && receiver && !object_isClass(receiver)) {
        static const char* const kAttributed[] = {
            "boundingRectWithSize:options:attributes:context:",
            "drawWithRect:options:attributes:context:",
            "sizeWithAttributes:",
            "drawInRect:withAttributes:",
            "drawAtPoint:withAttributes:",
        };
        for (const char* name : kAttributed) {
            if (strcmp(sel_name, name) != 0) continue;
            static const bool uiwatch = getenv("IOS32_UIWATCH") != nullptr;
            if (__builtin_expect(uiwatch, 0)) {
                NSLog(@"ios32: attrs send [%s %s] r2=%#x r3=%#x sp0=%#x sp1=%#x",
                      class_getName(receiver_class), sel_name, cpu.r[2],
                      cpu.r[3], memory_.read<uint32_t>(cpu.sp()),
                      memory_.read<uint32_t>(cpu.sp() + 4));
            }
            // Where the dictionary sits is not worth counting to: a struct
            // argument in front of it is two words or four depending on the
            // form, and a struct return moves everything along by one. Every
            // word of the outgoing argument area is asked whether it resolves
            // to a dictionary instead, and the one that does is the one.
            //
            // On spec, and said so: the words asked about are floats, option
            // bits and struct halves as often as they are objects, and the
            // guest has claimed nothing about any of them. See AskedOnSpec.
            const AskedOnSpec guessing;
            static Class dict_c = objc_getClass("NSDictionary");
            for (uint32_t slot = 2; slot < 10; ++slot) {
                const bool in_reg = slot < 4;
                const uint32_t at = in_reg ? 0 : cpu.sp() + (slot - 4) * 4;
                if (!in_reg &&
                    memory_.regionEnd(at) < static_cast<uint64_t>(at) + 4) {
                    break;
                }
                const uint32_t w = in_reg ? cpu.r[slot] : memory_.read<uint32_t>(at);
                id maybe = (id)objectFor(w);
                if (__builtin_expect(uiwatch, 0)) {
                    const void* c = maybe ? nativeClassOf(maybe) : nullptr;
                    NSLog(@"ios32:   slot %u = %#x -> %p (%s)%s", slot, w, maybe,
                          c ? class_getName((Class)c) : "not an object",
                          (c && classDescendsFrom(c, dict_c)) ? " DICT" : "");
                    if (c && classDescendsFrom(c, dict_c)) {
                        for (id k in (NSDictionary*)maybe) {
                            const void* kc = nativeClassOf(k);
                            NSLog(@"ios32:     key %p (%s)", k,
                                  kc ? class_getName((Class)kc) : "NOT AN OBJECT");
                        }
                    }
                }
                if (!maybe || !messageable(maybe)) continue;
                if (!classDescendsFrom(nativeClassOf(maybe), dict_c)) continue;
                bool dropped = false;
                id safe = ios32SanitisedPlist(maybe, 0, &dropped);
                if (safe && dropped) {
                    NSLog(@"ios32: an attribute %s could not hold was left out",
                          sel_name);
                    const uint32_t h = handleFor((void*)safe);
                    if (in_reg) cpu.r[slot] = h;
                    else memory_.write<uint32_t>(at, h);
                }
                break;
            }
            break;
        }
    }

    // A collection emptied into a buffer the guest owns.
    //
    // `^@` says "a pointer to an object" and these methods mean "a buffer of
    // N of them" -- nothing in the encoding tells the two apart, so the
    // generic path hands the callee the guest's own buffer and Foundation
    // writes *host* pointers into it, eight bytes each. The guest reads four
    // at a time and gets the low half of one pointer, then the high half of
    // the next: 0x0225c0f0 and its neighbours, a stable band of the guest's
    // address space that nothing maps. Swift's array subscript then retains
    // one, and libswiftCore reads an isa out of it, on a direct branch inside
    // the library that no bind can displace.
    //
    // Filled on this side and translated word by word instead, the same
    // bounce the other direction has in trampolineCall. The count comes from
    // the range where there is one and from the collection otherwise; it is
    // what decides how much of the guest's buffer may be written.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && receiver && !object_isClass(receiver)) {
        const bool objects_range = strcmp(sel_name, "getObjects:range:") == 0;
        const bool objects_all = strcmp(sel_name, "getObjects:") == 0;
        const bool objects_keys = strcmp(sel_name, "getObjects:andKeys:") == 0;
        static Class array_class = objc_getClass("NSArray");
        static Class dict_class = objc_getClass("NSDictionary");
        // The class only where the selector is one of the three: reading it
        // is a trap into the kernel for a framework's object, and every send
        // to an instance passes this line.
        const void* rc = objects_range || objects_all || objects_keys
                             ? nativeClassOf(receiver)
                             : nullptr;
        const bool host_array = classDescendsFrom(rc, array_class);
        const bool host_dict = classDescendsFrom(rc, dict_class);
        if (((objects_range || objects_all) && host_array) ||
            (objects_keys && host_dict)) {
            const uint32_t buf = cpu.r[2];
            uint32_t want = 0, from = 0;
            if (objects_range) {
                from = cpu.r[3];
                want = memory_.read<uint32_t>(cpu.sp());
            } else {
                want = static_cast<uint32_t>([(id)receiver count]);
            }
            const uint32_t keys = objects_keys ? cpu.r[3] : 0;
            const bool room =
                (!buf || memory_.regionEnd(buf) >=
                             static_cast<uint64_t>(buf) + want * 4) &&
                (!keys || memory_.regionEnd(keys) >=
                              static_cast<uint64_t>(keys) + want * 4);
            if (want < (1u << 20) && room) {
                std::vector<id> objects(want, nil), key_objects(want, nil);
                @try {
                    if (objects_range) {
                        [(NSArray*)receiver getObjects:objects.data()
                                                 range:NSMakeRange(from, want)];
                    } else if (objects_all) {
                        [(NSArray*)receiver getObjects:objects.data()
                                                 range:NSMakeRange(0, want)];
                    } else {
                        [(NSDictionary*)receiver getObjects:objects.data()
                                                    andKeys:key_objects.data()];
                    }
                } @catch (NSException* e) {
                    result.error =
                        std::string(sel_name) + ": " + ios32::exceptionForTheLogUTF8(e);
                    return result;
                }
                for (uint32_t i = 0; i < want; ++i) {
                    if (buf) memory_.write<uint32_t>(buf + i * 4,
                                                  handleFor((void*)objects[i]));
                    if (keys) memory_.write<uint32_t>(
                        keys + i * 4, handleFor((void*)key_objects[i]));
                }
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
    }

    // An index path's indexes, which are NSUIntegers: four bytes each in the
    // guest's array and eight in the host's. The generic path hands Foundation
    // the guest's buffer, and it reads two guest indexes as one -- [1, 2, 3]
    // came out as 1 - 0 - 0, and FBAudienceNetwork got back words the runtime
    // had no class for and compared them. Widened on the way in and narrowed on
    // the way out instead, like the object buffers above.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && receiver &&
        (strcmp(sel_name, "indexPathWithIndexes:length:") == 0 ||
         strcmp(sel_name, "initWithIndexes:length:") == 0 ||
         strcmp(sel_name, "getIndexes:") == 0 ||
         strcmp(sel_name, "getIndexes:range:") == 0)) {
        static Class path_class = objc_getClass("NSIndexPath");
        const bool on_class = object_isClass(receiver);
        // A short path is a tagged pointer, whose class is in its bits and
        // which nativeClassOf declines to read.
        const void* rc = on_class ? (const void*)receiver
                         : (reinterpret_cast<uintptr_t>(receiver) >> 63)
                             ? (const void*)object_getClass((id)receiver)
                             : nativeClassOf(receiver);
        const bool making = sel_name[0] != 'g';
        if (path_class && classDescendsFrom(rc, path_class) && making == (on_class || sel_name[0] == 'i')) {
            const uint32_t buf = cpu.r[2];
            if (making) {
                const uint32_t n = cpu.r[3];
                const bool room = n == 0 || (buf && memory_.regionEnd(buf) >=
                                                        static_cast<uint64_t>(buf) + n * 4ull);
                if (room && n <= (1u << 20)) {
                    std::vector<NSUInteger> wide(n);
                    for (uint32_t i = 0; i < n; ++i) wide[i] = memory_.read<uint32_t>(buf + i * 4);
                    id made = on_class
                                  ? [NSIndexPath indexPathWithIndexes:wide.data() length:n]
                                  : [(NSIndexPath*)receiver initWithIndexes:wide.data() length:n];
                    ++messages_;
                    returnToGuest(interpreter, made ? handleFor((void*)made) : 0u);
                    result.handled = true;
                    return result;
                }
            } else if (!on_class) {
                NSIndexPath* path = (NSIndexPath*)receiver;
                NSRange range = NSMakeRange(0, path.length);
                if (strcmp(sel_name, "getIndexes:range:") == 0)
                    range = NSMakeRange(cpu.r[3], memory_.read<uint32_t>(cpu.sp()));
                const bool room = !buf || memory_.regionEnd(buf) >=
                                              static_cast<uint64_t>(buf) + range.length * 4ull;
                if (room && NSMaxRange(range) <= path.length) {
                    std::vector<NSUInteger> wide(range.length);
                    if (range.length) [path getIndexes:wide.data() range:range];
                    for (NSUInteger i = 0; buf && i < range.length; ++i)
                        memory_.write<uint32_t>(buf + static_cast<uint32_t>(i) * 4,
                                             static_cast<uint32_t>(wide[i]));
                    ++messages_;
                    returnToGuest(interpreter, 0);
                    result.handled = true;
                    return result;
                }
            }
        }
    }

    // And an index set's, which add a range read and written through a
    // pointer: two words in the guest's NSRange, two of eight bytes here.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && receiver &&
        strcmp(sel_name, "getIndexes:maxCount:inIndexRange:") == 0 &&
        !object_isClass(receiver)) {
        static Class set_class = objc_getClass("NSIndexSet");
        if (set_class && classDescendsFrom(nativeClassOf(receiver), set_class)) {
            const uint32_t buf = cpu.r[2];
            const uint32_t max = cpu.r[3];
            const uint32_t range_at = memory_.read<uint32_t>(cpu.sp());
            const bool room = max <= (1u << 20) &&
                              (!buf || memory_.regionEnd(buf) >= static_cast<uint64_t>(buf) + max * 4ull) &&
                              (!range_at || memory_.regionEnd(range_at) >= static_cast<uint64_t>(range_at) + 8);
            if (room) {
                NSRange range = range_at ? NSMakeRange(memory_.read<uint32_t>(range_at),
                                                       memory_.read<uint32_t>(range_at + 4))
                                         : NSMakeRange(0, 0);
                std::vector<NSUInteger> wide(max ? max : 1);
                const NSUInteger got = [(NSIndexSet*)receiver getIndexes:wide.data()
                                                                maxCount:max
                                                            inIndexRange:range_at ? &range : nullptr];
                for (NSUInteger i = 0; buf && i < got; ++i)
                    memory_.write<uint32_t>(buf + static_cast<uint32_t>(i) * 4,
                                         static_cast<uint32_t>(wide[i]));
                if (range_at) {
                    memory_.write<uint32_t>(range_at, static_cast<uint32_t>(range.location));
                    memory_.write<uint32_t>(range_at + 4, static_cast<uint32_t>(range.length));
                }
                ++messages_;
                returnToGuest(interpreter, static_cast<uint32_t>(got));
                result.handled = true;
                return result;
            }
        }
    }

#if TARGET_OS_IPHONE
    // A bezier path's dash pattern, an array of CGFloats: four bytes each in
    // the guest, eight here, so the one-element pointee widening read the
    // first length right and the rest out of the next guest words.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && receiver && !object_isClass(receiver) &&
        (strcmp(sel_name, "setLineDash:count:phase:") == 0 ||
         strcmp(sel_name, "getLineDash:count:phase:") == 0) &&
        classDescendsFrom(nativeClassOf(receiver), [UIBezierPath class])) {
        UIBezierPath* path = (UIBezierPath*)receiver;
        const uint32_t pattern = cpu.r[2];
        if (sel_name[0] == 's') {
            const int32_t n = static_cast<int32_t>(cpu.r[3]);
            const uint32_t phase_bits = memory_.read<uint32_t>(cpu.sp());
            float phase;
            memcpy(&phase, &phase_bits, 4);
            const bool room = n >= 0 && n <= 4096 &&
                              (!pattern || memory_.regionEnd(pattern) >=
                                               static_cast<uint64_t>(pattern) + n * 4ull);
            if (room) {
                std::vector<CGFloat> wide(n > 0 ? n : 1);
                for (int32_t i = 0; pattern && i < n; ++i)
                    wide[i] = memory_.read<float>(pattern + static_cast<uint32_t>(i) * 4);
                [path setLineDash:pattern ? wide.data() : nullptr count:n phase:phase];
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        } else {
            const uint32_t count_at = cpu.r[3];
            const uint32_t phase_at = memory_.read<uint32_t>(cpu.sp());
            NSInteger n = 0;
            [path getLineDash:nullptr count:&n phase:nullptr];
            const bool room = n >= 0 && n <= 4096 &&
                              (!pattern || memory_.regionEnd(pattern) >=
                                               static_cast<uint64_t>(pattern) + n * 4ull);
            if (room) {
                std::vector<CGFloat> wide(n > 0 ? n : 1);
                CGFloat phase = 0;
                [path getLineDash:wide.data() count:&n phase:&phase];
                for (NSInteger i = 0; pattern && i < n; ++i)
                    memory_.write<float>(pattern + static_cast<uint32_t>(i) * 4,
                                      static_cast<float>(wide[i]));
                if (count_at) memory_.write<uint32_t>(count_at, static_cast<uint32_t>(n));
                if (phase_at) memory_.write<float>(phase_at, static_cast<float>(phase));
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
    }
#endif
