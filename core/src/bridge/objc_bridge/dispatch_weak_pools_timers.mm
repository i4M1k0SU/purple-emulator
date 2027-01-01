// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: weak references and autorelease pools, CVOpenGLESTextureCache and run loop timers.
    // The weak-reference half. A weak variable lives in guest memory, so what
    // it holds has to be the guest's word -- there is nowhere to keep a host
    // __weak slot that the guest could read.
    //
    // For a host object that is the same bargain handleFor already made -- the
    // table retains, so an object a guest holds outlives its native owner --
    // and it fails the same way, by keeping something alive rather than by
    // handing out a dangling pointer. Ios32HandleReaper is what notices the
    // difference.
    //
    // The guest's own instances have no table holding them, and they do die:
    // each slot naming one is written down (noteGuestWeakSlot) and zeroed when
    // the instance is recycled, which is the runtime's weak table done in guest
    // memory. Without it a delegate the guest keeps __weak is a dangling
    // pointer the moment its owner lets it go.
    //
    // And objc_loadWeakRetained answers at +1, as its name says: the compiler
    // follows it with an objc_release, and answering at +0 had that release
    // take a reference somebody else was holding.
    case 133: {
    if (sym == "_objc_initWeak" || sym == "_objc_storeWeak" ||
        sym == "_objc_copyWeak" || sym == "_objc_loadWeak" ||
        sym == "_objc_loadWeakRetained" || sym == "_objc_destroyWeak" ||
        sym == "_objc_moveWeak") {
        const uint32_t slot = cpu.r[0];
        uint32_t value = 0;
        if (sym == "_objc_loadWeak" || sym == "_objc_loadWeakRetained") {
            if (slot && memory_.isMapped(slot) &&
                static_cast<uint64_t>(slot) + 4 <= memory_.regionEnd(slot)) {
                value = memory_.read<uint32_t>(slot);
            }
        } else if (sym == "_objc_copyWeak" || sym == "_objc_moveWeak") {
            const uint32_t from = cpu.r[1];
            if (from && memory_.isMapped(from) &&
                static_cast<uint64_t>(from) + 4 <= memory_.regionEnd(from)) {
                value = memory_.read<uint32_t>(from);
            }
        } else if (sym != "_objc_destroyWeak") {
            value = cpu.r[1];
        }
        if (sym != "_objc_loadWeak" && sym != "_objc_loadWeakRetained" && slot &&
            memory_.isWritable(slot) &&
            static_cast<uint64_t>(slot) + 4 <= memory_.regionEnd(slot)) {
            memory_.write<uint32_t>(slot, value);
            noteGuestWeakSlot(slot, value);
        }
        if (sym == "_objc_moveWeak" && cpu.r[1] && memory_.isWritable(cpu.r[1]) &&
            static_cast<uint64_t>(cpu.r[1]) + 4 <= memory_.regionEnd(cpu.r[1])) {
            memory_.write<uint32_t>(cpu.r[1], 0);
            noteGuestWeakSlot(cpu.r[1], 0);
        }
        // A heap copy of ours is counted as an object's count is: one more
        // for the +1 objc_loadWeakRetained answers, and for objc_loadWeak's
        // the pool's release besides. One on its way out reads nil, as a weak
        // variable naming an object being deallocated does: answered at +0,
        // the release the compiler puts after the load would take another
        // holder's reference -- a queue's, say, that still has it to run.
        if ((sym == "_objc_loadWeakRetained" || sym == "_objc_loadWeak") && value &&
            isCountedGuestBlock(value)) {
            bool took = false;
            retainGuestBlock(value, false, &took);
            if (!took) value = 0;
            else if (sym == "_objc_loadWeak") autoreleaseGuestBlock(value);
        } else if ((sym == "_objc_loadWeakRetained" || sym == "_objc_loadWeak") &&
                   isHandle(value)) {
            // A host object's word is written by nobody when the object goes: the
            // word names nothing from then on and is never given to another, so it
            // is read as the nil it would be. One on its way out is nil as well,
            // and one that is there is taken before it is answered.
            id obj = (id)objectFor(value);
            if (!obj) {
                value = 0;
            } else if (messageable(obj) && !uikitOwnsLifetime(obj)) {
                if (!takeAReferenceIfAlive((void*)obj)) value = 0;
                else if (sym == "_objc_loadWeak") [obj autorelease];
                else if (ledgered(value)) guestTookReference(obj);
            }
        } else if (sym == "_objc_loadWeakRetained" && swiftCounting(value).retain) {
            if (!takeSwiftObjectIfAlive(value)) value = 0;
        } else if (sym == "_objc_loadWeakRetained" && value && !isHandle(value) &&
            memory_.isMapped(value) &&
            memory_.regionEnd(value) >= static_cast<uint64_t>(value) + 8 &&
            !messageable(memory_.base() + value) && !countsStandInFor(value)) {
            // Not an object this side counts; see the same test in the retain
            // arm above, which counts an instance laid out the guest's way.
        } else if (sym == "_objc_loadWeakRetained" && value) {
            id obj = (id)objectFor(value);
            if (obj && messageable(obj) &&
                ((reinterpret_cast<uintptr_t>(obj) >> 63) ||
                 isRegisteredClass((const void*)object_getClass(obj))) &&
                !uikitOwnsLifetime(obj)) {
                [obj retain];
                if (ledgered(value)) guestTookReference(obj);
                else guestInstanceRetained(obj);
            }
        }
        returnToGuest(interpreter, value);
        r.handled = true;
        return r;
    }
    }  // and on into case 134
    // Assignment to a strong variable, which is a load, a retain, a store and
    // a release in one call. The order matters and is the runtime's: retain
    // the new value before releasing the old, or assigning a thing to itself
    // frees it.
    case 134: {
    if (sym == "_objc_storeStrong") {
        const uint32_t slot = cpu.r[0];
        const uint32_t want = cpu.r[1];
        // A strong store of the literal of a host block this side holds no
        // reference to keeps it: see keepUnownedNativeBlock.
        guestKeepsNativeBlock(want);
        const bool usable = slot && memory_.isWritable(slot) &&
                            static_cast<uint64_t>(slot) + 4 <= memory_.regionEnd(slot);
        uint32_t had = usable ? memory_.read<uint32_t>(slot) : 0;
        // What the slot holds already is stored again without a word to it, as
        // the runtime does: retained here and given back nowhere, it was held
        // once more for every time.
        if (usable && had == want) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // A heap copy of ours is no object here but is counted as one: the
        // slot's reference is taken before the store and the one it held
        // given back after it, as the runtime does, and nothing at all for
        // the same block stored over itself -- on either road below, the
        // shell's included. See block_counts.mm.
        const bool block_moves = had != want;
        if (block_moves && isCountedGuestBlock(want)) retainGuestBlock(want);
        static const char* rcwatch = getenv("IOS32_RCWATCH");
        // A shell's host object is never counted from this side. The shell
        // table, which unlike the handles' is Swift's alone and holds what it
        // names to the end, owns one reference for the session and the guest's own counts
        // are its bookkeeping -- and the two do not balance, because an
        // object can reach the guest through a path that never retains
        // (a nib outlet written straight into an ivar) and leave through one
        // that releases: a guest then sends reloadData to a UITableView UIKit
        // has freed for exactly that reason.
        //
        // Nor is one Swift counts any of this side's to count: its own
        // method is, for the one stored and for the one that was there. See
        // swift_counts.mm.
        const bool swifts = block_moves && countSwiftObject(want, true);
        if (shell_objects_.count(want) || shell_objects_.count(had)) {
            if (usable) memory_.write<uint32_t>(slot, want);
            if (block_moves && isCountedGuestBlock(had)) releaseGuestBlock(had, "objc_storeStrong");
            if (block_moves) countSwiftObject(had, false);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // Asked whether it is an object before it is retained, as
        // _objc_retain asks: a guest that stores something else in a strong
        // slot has already lost, and the retain is where the host would go
        // with it -- a word off its own stack, say, after a proxy of its own
        // failed to capture a return value.
        id fresh = swifts ? nil : (id)objectFor(want);
        if (fresh && !messageable(fresh)) fresh = nil;
        if (fresh) {
            if (__builtin_expect(rcwatch != nullptr, 0) &&
                strstr(object_getClassName(fresh), rcwatch)) {
                NSLog(@"ios32: RC storeStrong+ %#x (%p) %s rc=%ld", want, (void*)fresh,
                      object_getClassName(fresh),
                      (long)CFGetRetainCount((CFTypeRef)fresh));
            }
            [fresh retain];
            // The guest's from here, and a host object's references are
            // counted; see guestTookReference.
            if (ledgered(want)) guestTookReference(fresh);
            else guestInstanceRetained(fresh);
        }
        if (usable) memory_.write<uint32_t>(slot, want);
        if (block_moves && isCountedGuestBlock(had)) releaseGuestBlock(had, "objc_storeStrong");
        if (had != want && !countSwiftObject(had, false)) {
            // The same question of what was there: a slot the guest filled
            // with something else is let go of without a message.
            id old = (id)objectFor(had);
            if (old && !messageable(old)) old = nil;
            if (old) {
                if (__builtin_expect(rcwatch != nullptr, 0) &&
                    strstr(object_getClassName(old), rcwatch)) {
                    NSLog(@"ios32: RC storeStrong- %#x (%p) %s rc=%ld", had, (void*)old,
                          object_getClassName(old),
                          (long)CFGetRetainCount((CFTypeRef)old));
                }
                // And let go of only where the guest has a reference to give
                // back: a strong ivar can hold what a nib wrote into it, which
                // no retain of the guest's ever paid for. An instance of the
                // guest's own is left to its own counts, as it always was.
                if (!ledgered(had)) guestLetGoOfItsLast(old);
                if (!ledgered(had) || guestMayRelease(old)) [old release];
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 135
    case 135: {
    if (sym == "_objc_autoreleasePoolPush") {
        void* token = objc_autoreleasePoolPush();
        guestPoolStack().push_back(token);
        returnToGuest(interpreter, opaqueHandle(token));
        r.handled = true;
        return r;
    }
    }  // and on into case 136
    case 136: {
    if (sym == "_objc_autoreleasePoolPop") {
        const void* token = opaqueFor(cpu.r[0]);
        auto& pools = guestPoolStack();
        if (token && !pools.empty() && pools.back() == token) {
            pools.pop_back();
            objc_autoreleasePoolPop(const_cast<void*>(token));
        } else if (token) {
            // Budgeted, because this is a per-frame shape. A game of this era
            // pushes a pool at the top of its loop and pops it at the bottom,
            // so a pop that does not match once does not match on any later
            // frame either -- and the line said the same thing sixty times a
            // second for the rest of the run.
            static uint64_t out_of_order = 0;
            if (++out_of_order <= 20) {
                NSLog(@"ios32: autorelease pool popped out of order; left to "
                       "the next drain");
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 137
    // Who is logged in, which on a phone is one answer and on the Mac the
    // simulator runs on is the person sitting at it.
    //
    // Nothing staged here imports these three -- they are the Foundation
    // spelling of getpwuid, which six apps do import -- but the generated
    // bridges answered them, and what they answered was the host: NSUserName
    // the account name, NSFullUserName the person's own name as they typed it
    // into Setup Assistant, and NSHomeDirectoryForUser a path under /Users.
    // Bridged by hand for the same reason getpwuid_r is: this is `mobile`, and
    // its home is the container the guest writes into.
    case 137: {
    if (sym == "_NSUserName" || sym == "_NSFullUserName") {
        // What a phone really says for both.
        returnToGuest(interpreter,
                      handleFor((void*)(sym == "_NSUserName" ? @"mobile"
                                                             : @"Mobile User")));
        r.handled = true;
        return r;
    }
    if (sym == "_NSHomeDirectoryForUser") {
        NSString* who = (NSString*)objectFor(cpu.r[0]);
        // The one account there is; anybody else has no home here, which is
        // the nil the real one answers for a user it cannot find.
        const bool mine = !who || ![who isKindOfClass:NSString.class] ||
                          [who isEqualToString:@"mobile"];
        returnToGuest(interpreter,
                      mine ? handleFor((void*)guestContainerPath(NSHomeDirectory()))
                           : 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 138

    // ---- CoreFoundation objects whose callout is a guest function
    //
    // The run-loop source's arrangement again (see case 85): CoreFoundation is
    // handed a record of this side's as the info pointer, and the record knows
    // the guest's function and the guest's own info. The record outlives the
    // object -- the bridge itself is never freed -- and the object is
    // invalidated when the session ends, so a repeating timer does not go on
    // calling into a guest that has gone. See shutdown().
    //
    // Arguments are words in order, a double taking two of them whatever its
    // parity -- the rule dispatch_source_set_timer spells out.
    case 138: {
#if TARGET_OS_IPHONE
    // CoreVideo's OpenGL ES texture cache. The real one is built inside an
    // EAGLContext, and handed one of the Metal backend's it answers "not a
    // valid sharegroup" and -6662; Everyplay asserts on that in
    // -allocVideoBuffers with its own context current, and its guests go on
    // drawing through nothing. On the Metal backend the cache is a token and
    // its textures ordinary GL names, filled from the pixel buffer; see
    // ios32::cacheTextureFromPixelBuffer for what that does and does not
    // reproduce. The other backend has a real EAGLContext and is given the real
    // cache.
    //
    // A weak import of these is answered as absent at load, which is what
    // GPUImage asks; see Loader. This is the strong import.
    if (strncmp(sym.c_str(), "_CVOpenGLESTexture", 18) == 0) {
        uint32_t core = 0, stack_off = 0;
        auto word = [&]() -> uint32_t {
            if (core < 4) return cpu.r[core++];
            const uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
            stack_off += 4;
            return v;
        };
        auto standIn = [&](uint32_t h, Class cls) -> id {
            id o = (id)objectFor(h);
            return o && object_getClass(o) == cls ? o : nil;
        };
        auto writeOut = [&](uint32_t at, uint32_t v) {
            if (at && memory_.isMapped(at)) memory_.write<uint32_t>(at, v);
        };
        bool answered = true;
        uint32_t out = 0;
        if (sym == "_CVOpenGLESTextureCacheCreate") {
            // (allocator, cacheAttributes, eaglContext, textureAttributes, cacheOut)
            word();
            const uint32_t attrs = word(), context = word(), tex_attrs = word();
            const uint32_t cache_out = word();
            if (metalGlActive()) {
                Ios32TextureCache* cache = [[Ios32TextureCache alloc] init];
                writeOut(cache_out, handleFor((void*)cache));
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: a CoreVideo texture cache on the Metal backend; "
                          @"its textures are filled from their pixel buffers once");
                }
            } else {
                CVOpenGLESTextureCacheRef cache = nullptr;
                out = static_cast<uint32_t>(CVOpenGLESTextureCacheCreate(
                    kCFAllocatorDefault, (CFDictionaryRef)objectFor(attrs),
                    (EAGLContext*)objectFor(context), (CFDictionaryRef)objectFor(tex_attrs),
                    &cache));
                writeOut(cache_out, cache ? handleFor((void*)cache) : 0);
            }
        } else if (sym == "_CVOpenGLESTextureCacheCreateTextureFromImage") {
            // (allocator, cache, sourceImage, textureAttributes, target,
            //  internalFormat, width, height, format, type, planeIndex, textureOut)
            word();
            const uint32_t cache = word(), image = word(), tex_attrs = word();
            const uint32_t target = word();
            const int32_t internal = static_cast<int32_t>(word());
            const int32_t width = static_cast<int32_t>(word());
            const int32_t height = static_cast<int32_t>(word());
            const uint32_t format = word(), type = word(), plane = word();
            const uint32_t tex_out = word();
            if (standIn(cache, [Ios32TextureCache class])) {
                const uint32_t name = ios32::cacheTextureFromPixelBuffer(
                    objectFor(image), target, internal, width, height, format, type, plane);
                if (name) {
                    Ios32CacheTexture* t = [[Ios32CacheTexture alloc] init];
                    t->name_ = name;
                    t->target_ = target;
                    writeOut(tex_out, handleFor((void*)t));
                } else {
                    writeOut(tex_out, 0);
                    out = static_cast<uint32_t>(kCVReturnInvalidArgument);
                }
            } else {
                CVOpenGLESTextureRef tex = nullptr;
                out = static_cast<uint32_t>(CVOpenGLESTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, (CVOpenGLESTextureCacheRef)objectFor(cache),
                    (CVImageBufferRef)objectFor(image), (CFDictionaryRef)objectFor(tex_attrs),
                    target, internal, width, height, format, type, plane, &tex));
                writeOut(tex_out, tex ? handleFor((void*)tex) : 0);
            }
        } else if (sym == "_CVOpenGLESTextureCacheFlush") {
            const uint32_t cache = word();
            if (!standIn(cache, [Ios32TextureCache class]) && objectFor(cache))
                CVOpenGLESTextureCacheFlush((CVOpenGLESTextureCacheRef)objectFor(cache), 0);
        } else if (sym == "_CVOpenGLESTextureGetName" || sym == "_CVOpenGLESTextureGetTarget" ||
                   sym == "_CVOpenGLESTextureIsFlipped") {
            const uint32_t h = word();
            if (Ios32CacheTexture* t = standIn(h, [Ios32CacheTexture class])) {
                out = sym == "_CVOpenGLESTextureGetName"     ? t->name_
                      : sym == "_CVOpenGLESTextureGetTarget" ? t->target_
                                                             : 0;
            } else if (CVOpenGLESTextureRef tex = (CVOpenGLESTextureRef)objectFor(h)) {
                out = sym == "_CVOpenGLESTextureGetName"     ? CVOpenGLESTextureGetName(tex)
                      : sym == "_CVOpenGLESTextureGetTarget" ? CVOpenGLESTextureGetTarget(tex)
                                                             : CVOpenGLESTextureIsFlipped(tex);
            }
        } else if (sym == "_CVOpenGLESTextureGetCleanTexCoords") {
            // (texture, lowerLeft, lowerRight, upperRight, upperLeft), each a
            // GLfloat[2]. A texture filled from the buffer's first row down
            // is not flipped: its first row is the top of the picture.
            const uint32_t h = word();
            const uint32_t at[4] = {word(), word(), word(), word()};
            float corners[4][2] = {{0, 1}, {1, 1}, {1, 0}, {0, 0}};
            if (!standIn(h, [Ios32CacheTexture class])) {
                if (CVOpenGLESTextureRef tex = (CVOpenGLESTextureRef)objectFor(h)) {
                    CVOpenGLESTextureGetCleanTexCoords(tex, corners[0], corners[1],
                                                       corners[2], corners[3]);
                }
            }
            for (int i = 0; i < 4; ++i) {
                if (!at[i] || !memory_.isMapped(at[i])) continue;
                memcpy(memory_.host(at[i]), corners[i], sizeof corners[i]);
            }
        } else {
            answered = false;
        }
        if (answered) {
            returnToGuest(interpreter, out);
            r.handled = true;
            return r;
        }
    }
#endif
    if (sym == "_CFRunLoopTimerCreate" || sym == "_CFRunLoopTimerCreateWithHandler" ||
        sym == "_CFRunLoopObserverCreate" || sym == "_CFFileDescriptorCreate") {
        uint32_t core = 0, stack_off = 0;
        auto word = [&]() -> uint32_t {
            if (core < 4) return cpu.r[core++];
            const uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
            stack_off += 4;
            return v;
        };
        auto dbl = [&]() -> double {
            const uint64_t lo = word();
            const uint64_t bits = lo | (static_cast<uint64_t>(word()) << 32);
            double d;
            memcpy(&d, &bits, 8);
            return d;
        };
        // CFRunLoopTimerContext, CFRunLoopObserverContext and
        // CFFileDescriptorContext are the same five words: version, info,
        // retain, release, copyDescription. The record keeps the info and the
        // guest's functions. The guest's retain is entered here, before the
        // object is made, and its answer is the info from then on; around each
        // callout of a timer or a descriptor inside the callout
        // (GuestInfoCalloutHold). CoreFoundation is given functions that count
        // its holds, and the guest's release is entered from the main queue
        // once the last has gone: after the invalidation, which a one-shot
        // timer has once it has fired, and after any callout in flight. See
        // guest_info_hold.h for why nothing of the guest's is given to it.
        auto record = [&](uint32_t callout, uint32_t ctx) -> GuestCallout* {
            const GuestCFContext words = guestCFContextAt(memory_, ctx);
            GuestCallout* c = &cf_callouts_.emplace_back();
            c->bridge = this;
            c->fn = callout;
            c->info = words.info;
            c->hold.take(words);
            retainGuestInfoFirst(c);
            return c;
        };
        // Whether CoreFoundation is given the counting functions: where the
        // guest gave a function of its own, and so has one to be answered back.
        auto counted = [](const GuestCallout* c) {
            return c->hold.retain || c->hold.release || c->hold.describe;
        };
        // An object CoreFoundation would not make has had the guest's retain
        // and is given back the release CoreFoundation would have made: here,
        // on the thread that asked, where nothing of CoreFoundation's is held.
        auto unmade = [&](GuestCallout* c) {
            if (c->hold.held) callGuestInfoFunction(c->hold.release, c->info, "release", nullptr);
        };
        word();  // the allocator, which is always the default here
        CFTypeRef made = nullptr;
        if (sym == "_CFRunLoopTimerCreate" || sym == "_CFRunLoopTimerCreateWithHandler") {
            const double fire = dbl(), interval = dbl();
            const CFOptionFlags flags = word();
            const CFIndex order = static_cast<int32_t>(word());
            if (sym == "_CFRunLoopTimerCreateWithHandler") {
                const uint32_t block = word();
                const uint32_t invoke = block ? blockInvokeOf(block) : 0;
                if (invoke) {
                    // Held for good: the timer calls it until it is
                    // invalidated, and nothing here hears of that.
                    const uint32_t kept = retainGuestBlock(block);
                    ObjCBridge* self = this;
                    made = CFRunLoopTimerCreateWithHandler(
                        nullptr, fire, interval, flags, order, ^(CFRunLoopTimerRef t) {
                            std::string why;
                            self->callGuestPointer(invoke, {kept, self->handleFor((void*)t)},
                                            {}, nullptr, &why);
                        });
                }
            } else {
                const uint32_t callout = word(), ctx = word();
                if (callout) {
                    GuestCallout* rec = record(callout, ctx);
                    CFRunLoopTimerContext host{
                        0, rec, counted(rec) ? &countGuestInfoHold<GuestCallout> : nullptr,
                        counted(rec) ? &dropGuestInfoHold<GuestCallout> : nullptr, nullptr};
                    made = CFRunLoopTimerCreate(
                        nullptr, fire, interval, flags, order,
                        [](CFRunLoopTimerRef t, void* info) {
                            auto* c = static_cast<GuestCallout*>(info);
                            const GuestInfoCalloutHold hold(*c);
                            std::string why;
                            if (!c->bridge->callGuestPointer(c->fn,
                                                      {c->bridge->handleFor((void*)t), hold.info},
                                                      {}, nullptr, &why))
                                NSLog(@"ios32: a CFRunLoopTimer's callout FAILED: %s", why.c_str());
                        },
                        &host);
                    if (made) rec->object = made;
                    else unmade(rec);
                }
            }
        } else if (sym == "_CFRunLoopObserverCreate") {
            const CFOptionFlags activities = word();
            const Boolean repeats = word() != 0;
            const CFIndex order = static_cast<int32_t>(word());
            const uint32_t callout = word(), ctx = word();
            if (callout) {
                GuestCallout* rec = record(callout, ctx);
                CFRunLoopObserverContext host{
                    0, rec, counted(rec) ? &countGuestInfoHold<GuestCallout> : nullptr,
                    counted(rec) ? &dropGuestInfoHold<GuestCallout> : nullptr, nullptr};
                made = CFRunLoopObserverCreate(
                    nullptr, activities, repeats, order,
                    [](CFRunLoopObserverRef o, CFRunLoopActivity activity, void* info) {
                        auto* c = static_cast<GuestCallout*>(info);
                        std::string why;
                        c->bridge->callGuestPointer(c->fn,
                                             {c->bridge->handleFor((void*)o),
                                              static_cast<uint32_t>(activity), c->info},
                                             {}, nullptr, &why);
                    },
                    &host);
                if (!made) unmade(rec);
            }
        } else {
            // A descriptor of the guest's own -- the same number on the host --
            // watched by CoreFoundation, which calls back with which of read
            // and write is ready.
            const int fd = static_cast<int32_t>(word());
            const Boolean close_on_invalidate = word() != 0;
            const uint32_t callout = word(), ctx = word();
            if (callout && libc_.guestOwnsFd(fd)) {
                GuestCallout* rec = record(callout, ctx);
                CFFileDescriptorContext host{
                    0, rec, counted(rec) ? &countGuestInfoHoldMutable<GuestCallout> : nullptr,
                    counted(rec) ? &dropGuestInfoHoldMutable<GuestCallout> : nullptr, nullptr};
                made = CFFileDescriptorCreate(
                    nullptr, fd, close_on_invalidate,
                    [](CFFileDescriptorRef f, CFOptionFlags types, void* info) {
                        auto* c = static_cast<GuestCallout*>(info);
                        const GuestInfoCalloutHold hold(*c);
                        std::string why;
                        c->bridge->callGuestPointer(c->fn,
                                             {c->bridge->handleFor((void*)f),
                                              static_cast<uint32_t>(types), hold.info},
                                             {}, nullptr, &why);
                    },
                    &host);
                if (!made) unmade(rec);
            }
        }
        if (made) {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            cf_callout_objects_.insert(made);
        }
        returnToGuest(interpreter, made ? handleFor((void*)made) : 0);
        r.handled = true;
        return r;
    }
    // The context a timer was made with, back into the guest's five words.
    // What the host timer holds is the record above, so its info is the info
    // the guest's retain answered, or the guest's info where it gave none;
    // retain, release and copyDescription are the guest's own words. An
    // invalidated timer has no info -- CoreFoundation takes it away at the
    // invalidation that releases it -- and still has its functions, so the
    // record is found by the timer then, the latest made for it first, and
    // only for a timer whose functions are the record's counting ones: a timer
    // that is not one of these -- made with a handler, or an NSTimer -- may
    // stand where one went, and has no record. A timer with no record, or one
    // that is not a timer, has no context: every word zero, as CoreFoundation
    // answers for a context-less timer.
    if (sym == "_CFRunLoopTimerGetContext") {
        const uint32_t out = cpu.r[1];
        uint32_t words[5] = {0, 0, 0, 0, 0};
        if (CFTypeRef t = (CFTypeRef)objectFor(cpu.r[0]);
            t && CFGetTypeID(t) == CFRunLoopTimerGetTypeID()) {
            CFRunLoopTimerContext host{};
            CFRunLoopTimerGetContext((CFRunLoopTimerRef)t, &host);
            const bool ours = host.info || host.retain == &countGuestInfoHold<GuestCallout>;
            for (auto c = cf_callouts_.rbegin(); ours && c != cf_callouts_.rend(); ++c) {
                if (&*c != host.info && (host.info || c->object != t)) continue;
                words[1] = host.info ? c->info : 0;
                words[2] = c->hold.retain;
                words[3] = c->hold.release;
                words[4] = c->hold.describe;
                break;
            }
        }
        if (out && memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 20) {
            memcpy(memory_.host(out), words, sizeof words);
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }
    }  // switch (entry)

    for (Route which : {Route::Gles, Route::Al, Route::Cg, Route::Audio, Route::Libc}) {
        if (which == route) continue;  // already tried
        int got = tryBridge(which);
        if (got == 1) return r;
        if (got == -1) { r.error = err; return r; }
    }

    // The generated table, tried after every hand-written bridge has declined.
    // Last on purpose: several of the shims above deliberately do not behave
    // like the SDK -- CFSocketCreate answers NULL, the GL entry points are
    // redirected to Metal, usleep parks a guest thread on its trap -- and a generated
    // forward that shadowed one of those would be a silent regression. The
    // generator refuses to emit any symbol they claim, and this order means it
    // could not matter even if it did.
    if (gen::Handler h = gen::lookup(sym.str())) {
        if (gen_handler_.size() <= import_index) {
            gen_handler_.resize(loader_.imports().size(), nullptr);
        }
        gen_handler_[import_index] = h;
        route_[import_index] = Route::Gen;
        gen::Frame f(interpreter, memory_, *this);
        f.named(sym.c_str());
        h(f);
        cpu.pc() = lr & ~1u;
        r.handled = true;
        return r;
    }

    r.error = "no bridge for " + sym.str();
