// Part of core/src/bridge/objc_bridge.mm: registrations, guest data and shells, and materialiseClass().
// libobjc's own, not in the SDK's headers: objc_storeWeak, but nil where the
// object is being deallocated or refuses weak references, where
// objc_storeWeak ends the process. Nothing published does that, and a
// registrar may be a framework object with a count of its own: see
// nameCameraDelegate for what was measured.
extern "C" id objc_storeWeakOrNil(id* location, id obj);
extern "C" id objc_loadWeakRetained(id* location);

void ObjCBridge::noteRegistration(void* receiver, const char* sel_name,
                                  const std::vector<uint64_t>& args) {
    // The observer is the first real argument in every one of these, and the
    // key path the second where there is one. A block-based observation hands
    // back a token instead, which is a Foundation object rather than the
    // guest's, and noteScheduledSource is where a token belongs.
    static const struct { const char* selector; bool key_path; } kEntering[] = {
        {"addObserver:selector:name:object:", false},
        {"addObserver:forKeyPath:options:context:", true},
    };
    // And an observation by key path the guest takes off itself, which
    // leaves the record with it: the send has answered, so Foundation had
    // one to take off. The last one recorded of that observer, key path and
    // object goes, as Foundation takes off the last one added of them; a
    // record does not keep the context, and two that differ in that alone
    // are taken off at the session's end the same way.
    if (args.size() >= 4 && (strcmp(sel_name, "removeObserver:forKeyPath:") == 0 ||
                             strcmp(sel_name, "removeObserver:forKeyPath:context:") == 0)) {
        id observer = (id)args[2];
        NSString* path = (__bridge NSString*)(void*)args[3];
        if (!observer || !path || !ownsInstance(observer)) return;
        const std::string key_path = path.UTF8String;
        Registration gone{};
        {
            std::lock_guard<std::mutex> held(registrations_mutex_);
            for (size_t i = registrations_.size(); i-- > 0;) {
                const Registration& r = registrations_[i];
                // The slot read as a word: a registrar that has gone reads nil
                // there, and the receiver, which has just answered, is alive.
                if (r.observer != (void*)observer || r.key_path != key_path ||
                    *static_cast<id*>(r.registrar) != (id)receiver)
                    continue;
                gone = r;
                registrations_.erase(registrations_.begin() + static_cast<ptrdiff_t>(i));
                break;
            }
            if (gone.registrar &&
                std::none_of(registrations_.begin(), registrations_.end(),
                             [&](const Registration& r) { return r.observer == (void*)observer; }))
                registered_observers_.erase(observer);
        }
        if (gone.registrar) endRegistration(gone, false);
        return;
    }
    for (const auto& entry : kEntering) {
        if (strcmp(sel_name, entry.selector) != 0) continue;
        if (args.size() < (entry.key_path ? 4u : 3u)) return;
        id observer = (id)args[2];
        // Only the guest's own. A host object the guest happened to pass is
        // the launcher's to manage, and unregistering it would be this session
        // reaching into another's.
        if (!observer || !ownsInstance(observer)) return;
        Registration r{};
        // Named weakly, and not held: neither Foundation's notification
        // centre nor key-value observing keeps the object it registers with
        // alive, and an object observed until the observer goes -- an object
        // observing itself, for good -- would never be freed. Weakly, for the
        // reason scheduled_sources_ holds its own: the guest is free to
        // release the registrar long before the session ends, and its
        // allocator hands the bytes to the next object, so a bare pointer here
        // would name whatever took its place and unregister that instead.
        //
        // A registrar the runtime will not name weakly is retained instead,
        // as every one was before: one of a class that refuses weak
        // references -- -allowsWeakReference answering NO, which key-value
        // observing and the notification centre take -- would otherwise keep
        // the registration after the observer's block was recycled, and tell
        // it the next change. Retained with -_tryRetain, NSObject's
        // retain-unless-deallocating, which a class with a retain and release
        // of its own answers for itself: one being deallocated is declined,
        // its observations go with it, and it is not recorded, since a retain
        // would not hold it and the release would be one too many.
        // -_tryRetain is not in the SDK, and nothing published takes a
        // reference only to an object that is not on its way out: see
        // objectIsDeallocating in handles.mm for what was measured.
        if (!receiver) return;
        id* slot = new id(nil);
        if (!objc_storeWeakOrNil(slot, (id)receiver)) {
            static const SEL try_retain = sel_registerName("_tryRetain");
            const bool held =
                class_respondsToSelector(object_getClass((id)receiver), try_retain) &&
                ((BOOL (*)(id, SEL))objc_msgSend)((id)receiver, try_retain);
            if (!held) {
                delete slot;
                return;
            }
            *slot = (id)receiver;
            r.held = true;
        }
        r.registrar = slot;
        r.observer = observer;
        if (entry.key_path) {
            NSString* path = (__bridge NSString*)(void*)args[3];
            if (path) r.key_path = path.UTF8String;
        } else if (args.size() >= 5) {
            // And what it observes, for a delivery held from the guest whose
            // method takes no notification to tell it by (see
            // observesNotification): the selector, and the name where it is a
            // framework's string -- nil is every name, and a string of the
            // guest's own is not asked and matches nothing.
            r.selector = (const void*)args[3];
            id name = (id)(void*)args[4];
            if (!name) {
                r.any_name = true;
            } else if (const char* text = frameworkUTF8(name)) {
                r.name = text;
            }
        }
        std::lock_guard<std::mutex> held(registrations_mutex_);
        registrations_.push_back(r);
        registered_observers_.insert(observer);
        return;
    }
}

// See the header. A linear walk: it is asked only while a lifecycle
// notification is being held from the guest, for a call of a method that
// takes no argument (see withholdAppEventCall).
bool ObjCBridge::observesNotification(const void* observer, const char* selector,
                                      const char* name) {
    if (!observer || !selector || !name) return false;
    std::lock_guard<std::mutex> held(registrations_mutex_);
    if (!registered_observers_.count(observer)) return false;
    for (const Registration& r : registrations_) {
        if (r.observer != observer || !r.key_path.empty() || !r.selector) continue;
        if (strcmp(sel_getName((SEL)r.selector), selector) != 0) continue;
        if (r.any_name || r.name == name) return true;
    }
    return false;
}

void ObjCBridge::endRegistration(const Registration& r, bool unregister) {
    id* slot = static_cast<id*>(r.registrar);
    if (!slot) return;
    id registrar = !unregister ? nil : r.held ? [*slot retain] : objc_loadWeakRetained(slot);
    if (registrar) {
        // Foundation raises for a key path that is no longer registered, and
        // the guest is entitled to have removed its own observation already.
        @try {
            if (r.key_path.empty()) {
                [registrar removeObserver:(id)r.observer];
            } else {
                [registrar removeObserver:(id)r.observer
                               forKeyPath:@(r.key_path.c_str())];
            }
        } @catch (NSException*) {
        }
        [registrar release];
    }
    if (r.held) {
        [*slot release];
    } else {
        objc_storeWeak(slot, nil);
    }
    delete slot;
}

// A guest-readable class_t standing for a class this side owns.
//
// Swift does not message a class to learn about it; it reads it. Inline
// dispatch takes the object's first word and indexes the metadata from there,
// and walking to a superclass means reading that field and then reading the
// class it names. A handle is a number with no memory behind it, so the first
// guest that walked into one faulted on `data` at +0x10 -- which is what a
// Swift class whose superclass is a framework class does on its first use.
//
// Laid out the way the guest's own classes are, because that is the only
// layout its compiled code knows: class_t is five words, class_ro_t begins
// with flags and the two sizes. Only what a walk reads is filled in; there are
// no methods here and there is no need for any, because a send to one of these
// resolves through objectFor and the host's own runtime.
// What the guest's own runtime would have found. Walked here because an
// object whose class could not be made has no host class to ask -- Swift lays
// out metadata the Objective-C side was never meant to read, and the word
// where a class_ro_t belongs can hold anything at all. The method lists are
// still where a 32-bit runtime would look for them, so this looks there.
//
// Counted, because each name on the way is a string copied out of guest memory
// and compared: see methodListWalks.
static std::atomic<uint64_t> g_method_list_walks{0};
static std::atomic<uint64_t> g_method_list_names{0};
uint64_t ObjCBridge::methodListWalks() {
    return g_method_list_walks.load(std::memory_order_relaxed);
}
uint64_t ObjCBridge::methodListNamesRead() {
    return g_method_list_names.load(std::memory_order_relaxed);
}
// And each class a send asked the two maps of guest methods about; see
// guestImpClassesAsked.
static std::atomic<uint64_t> g_guest_imp_classes_asked{0};
uint64_t ObjCBridge::guestImpClassesAsked() {
    return g_guest_imp_classes_asked.load(std::memory_order_relaxed);
}

uint32_t ObjCBridge::guestImpByWalking(uint32_t guest_obj, const char* sel_name,
                                       std::string* types) const {
    g_method_list_walks.fetch_add(1, std::memory_order_relaxed);
    if (!guest_obj || !memory_.isMapped(guest_obj) ||
        memory_.regionEnd(guest_obj) < static_cast<uint64_t>(guest_obj) + 4) {
        return 0;
    }
    uint32_t cls = memory_.read<uint32_t>(guest_obj);
    static const bool watch = getenv("IOS32_WALKWATCH") != nullptr;
    if (__builtin_expect(watch, 0)) {
        NSLog(@"ios32: walk %s from obj %#x isa %#x", sel_name, guest_obj, cls);
    }
    for (int depth = 0; depth < 12 && cls; ++depth) {
        if (!memory_.isMapped(cls) ||
            memory_.regionEnd(cls) < static_cast<uint64_t>(cls) + 20) {
            return 0;
        }
        const uint32_t ro = memory_.read<uint32_t>(cls + 16) & ~3u;
        if (ro && memory_.isMapped(ro) &&
            memory_.regionEnd(ro) >= static_cast<uint64_t>(ro) + 24) {
            const uint32_t list = memory_.read<uint32_t>(ro + 20);
            if (list && memory_.isMapped(list) &&
                memory_.regionEnd(list) >= static_cast<uint64_t>(list) + 8) {
                const uint32_t entsize = memory_.read<uint32_t>(list);
                const uint32_t count = memory_.read<uint32_t>(list + 4);
                const uint32_t end = memory_.regionEnd(list);
                if (entsize >= 12 && entsize <= 64) {
                    for (uint32_t i = 0; i < count && i < 4096; ++i) {
                        const uint32_t rec = list + 8 + i * entsize;
                        if (rec + 12 > end) break;
                        g_method_list_names.fetch_add(1, std::memory_order_relaxed);
                        const std::string name =
                            guestString(memory_.read<uint32_t>(rec));
                        if (name != sel_name) continue;
                        if (types) *types = guestString(memory_.read<uint32_t>(rec + 4));
                        return memory_.read<uint32_t>(rec + 8);
                    }
                }
            }
        }
        const uint32_t super = memory_.read<uint32_t>(cls + 4);
        if (__builtin_expect(watch, 0)) {
            NSLog(@"ios32:   at %#x ro %#x -> super %#x", cls,
                  memory_.read<uint32_t>(cls + 16) & ~3u, super);
        }
        if (super == cls) return 0;
        cls = super;
    }
    return 0;
}

// A guest-readable head for an object this side owns.
//
// The same problem shadow classes solve, one size up. Swift reads an object
// before it messages one: String(_cocoaString:) takes the first word to find
// the class and demangles its name to decide whether the string is already a
// native one. A token has no first word, and the read faulted -- and there is
// no overriding the function that does it, because libswiftCore calls its own
// entry points directly and a bind is the only thing this side can displace.
//
// So the guest is given four bytes it can read: a block whose first word is
// the stand-in class_t for what the object really is. Nothing else is in it.
// Every message still resolves through objectFor to the object itself, and the
// block is kept for as long as the session is, because the guest may hold it.
// A Mach-O header for each loaded image, built in guest memory.
//
// Swift finds its type metadata by walking the images the process has: it
// registers a callback with dyld and reads __swift2_proto and friends out of
// each header it is handed. This host has no dyld and its images are not
// Mach-O at all -- they are flat tables -- so there is nothing to hand over
// and the callback was never called. Conformance lookups then answered null,
// and the guest dereferenced one.
//
// What the callback actually reads is a header, its segments and their
// sections, so that is what is written: enough of a 32-bit Mach-O for
// getsectiondata to find a section by name. Nothing points at real file
// contents -- every offset is the address, because the image is already
// mapped where it says it is.
const std::vector<std::pair<uint32_t, uint32_t>>& ObjCBridge::machHeaders() {
    if (mach_headers_made_) return mach_headers_;
    mach_headers_made_ = true;
    for (const auto& [img, slide] : loader_.images()) {
        // The sections of each segment, in the order the image lists them.
        std::vector<std::pair<std::string, std::vector<const ImageSection*>>> segs;
        for (uint32_t i = 0; i < img->sectionCount(); ++i) {
            const ImageSection* sec = &img->sections()[i];
            std::string seg(img->str(sec->seg_name_off));
            auto it = std::find_if(segs.begin(), segs.end(),
                                   [&](const auto& p) { return p.first == seg; });
            if (it == segs.end()) {
                segs.push_back({seg, {sec}});
            } else {
                it->second.push_back(sec);
            }
        }
        uint32_t size = 28;  // mach_header
        for (const auto& [name, list] : segs) {
            size += 56 + 68 * static_cast<uint32_t>(list.size());
        }
        const uint32_t base = allocGuest(size);
        if (!base) continue;
        auto put = [&](uint32_t at, uint32_t v) { memory_.write<uint32_t>(at, v); };
        auto put16 = [&](uint32_t at, const std::string& n) {
            for (uint32_t i = 0; i < 16; ++i) {
                memory_.write<uint8_t>(at + i, i < n.size() ? (uint8_t)n[i] : 0);
            }
        };
        put(base, 0xFEEDFACEu);                     // magic
        put(base + 4, 12);                          // CPU_TYPE_ARM
        put(base + 8, 9);                           // CPU_SUBTYPE_ARM_V7
        put(base + 12, slide ? 6u : 2u);            // MH_DYLIB : MH_EXECUTE
        put(base + 16, static_cast<uint32_t>(segs.size()));
        put(base + 20, size - 28);                  // sizeofcmds
        put(base + 24, 0);                          // flags
        uint32_t at = base + 28;
        for (const auto& [name, list] : segs) {
            const uint32_t cmdsize = 56 + 68 * static_cast<uint32_t>(list.size());
            uint32_t lo = 0xFFFFFFFFu, hi = 0;
            for (const ImageSection* sec : list) {
                lo = std::min(lo, sec->addr);
                hi = std::max(hi, sec->addr + sec->size);
            }
            if (lo == 0xFFFFFFFFu) lo = 0;
            put(at, 1);                             // LC_SEGMENT
            put(at + 4, cmdsize);
            put16(at + 8, name);
            put(at + 24, lo);                       // vmaddr, unslid
            put(at + 28, hi > lo ? hi - lo : 0);    // vmsize
            put(at + 32, lo);                       // fileoff -- see above
            put(at + 36, hi > lo ? hi - lo : 0);    // filesize
            put(at + 40, 7);                        // maxprot
            put(at + 44, 5);                        // initprot
            put(at + 48, static_cast<uint32_t>(list.size()));
            put(at + 52, 0);                        // flags
            uint32_t s_at = at + 56;
            for (const ImageSection* sec : list) {
                put16(s_at, std::string(img->str(sec->sect_name_off)));
                put16(s_at + 16, name);
                put(s_at + 32, sec->addr);
                put(s_at + 36, sec->size);
                put(s_at + 40, sec->addr);          // offset
                put(s_at + 44, 0);                  // align
                put(s_at + 48, 0);
                put(s_at + 52, 0);
                put(s_at + 56, 0);                  // flags
                put(s_at + 60, 0);
                put(s_at + 64, 0);
                s_at += 68;
            }
            at += cmdsize;
        }
        mach_headers_.push_back({base, slide});
    }
    return mach_headers_;
}

void* ObjCBridge::makeGuestMutableData(const void* bytes, uint32_t len, uint32_t capacity) {
    const uint32_t room = std::max<uint32_t>(std::max<uint32_t>(len, capacity), 1);
    const uint32_t addr = libc_.heap().alloc(room);
    if (!addr) return nullptr;
    if (len && bytes) memcpy(memory_.host(addr), bytes, len);
    return (void*)[[Ios32GuestData alloc] initWithGuestBlock:addr
                                                      length:len
                                                        heap:&libc_.heap()
                                                      memory:&memory_];
}

void* ObjCBridge::makeGuestData(const void* bytes, uint32_t len) {
    const uint32_t addr = libc_.heap().alloc(len ? len : 1);
    if (!addr) return nullptr;
    if (len && bytes) memcpy(memory_.host(addr), bytes, len);
    // An immutable data keeps the buffer it is given, where a mutable one
    // copies it (see Ios32GuestData): measured on the simulator and on the
    // Mac, -bytes of what this makes is memory_.host(addr) itself, so guestData()
    // answers the guest address and does not copy.
    //
    // Given back with the data, because what comes through here is every file
    // a guest reads with +dataWithContentsOfFile: -- textures, sounds, levels,
    // again for every level -- and a session would otherwise hold all of them
    // in its arena at once. Only into the session that made it: a data the
    // guest leaves in an autorelease pool can outlive the session, and a later
    // one may have been made at the same address.
    ObjCBridge* const maker = this;
    const uint64_t session = serial_;
    return (void*)[[NSData alloc]
        initWithBytesNoCopy:memory_.host(addr)
                     length:len
                deallocator:^(void*, NSUInteger) {
                    ObjCBridge* b = ObjCBridge::live();
                    if (b == maker && b->serial() == session) b->freeGuestBlockFromHost(addr);
                }];
}

void ObjCBridge::freeGuestBlockFromHost(uint32_t addr) {
    if (!addr || shut_down_ || died_) return;
    // The heap is bridge state like any other; a deallocation on a framework's
    // thread takes it here, and one inside a bridge call already holds it.
    BridgeSection section(*this);
    libc_.heap().free(addr);
}

uint32_t ObjCBridge::guestAddressOfData(const void* data) const {
    // Walked rather than asked: see "Validate without messaging".
    static Class const guest_data = [Ios32GuestData class];
    for (Class c = data ? object_getClass((id)data) : nullptr; c; c = class_getSuperclass(c)) {
        if (c == guest_data) return [(Ios32GuestData*)data ios32GuestAddress];
    }
    return 0;
}

uint32_t ObjCBridge::guestDeclaredSize(const void* cls) const {
    auto own = synthesised_guest_.find(cls);
    if (own == synthesised_guest_.end()) return 0;
    const uint32_t isa = own->second;
    const uint64_t data_at = static_cast<uint64_t>(isa) + kClassData + 4;
    if (!isa || !memory_.isMapped(isa) || data_at > memory_.regionEnd(isa)) return 0;
    const uint32_t ro = memory_.read<uint32_t>(isa + kClassData) & ~3u;
    if (!ro || !memory_.isMapped(ro) ||
        static_cast<uint64_t>(ro) + kRoInstanceSize + 4 > memory_.regionEnd(ro)) {
        return 0;
    }
    // As the guest's runtime left it, for a class whose ivars were slid.
    auto slid = fixed_slide_.find(cls);
    return memory_.read<uint32_t>(ro + kRoInstanceSize) +
           (slid == fixed_slide_.end() ? 0u : slid->second);
}

uint32_t ObjCBridge::ivarsAboveSwiftClass(const void* cls) {
    // ClassFlags, the word after the five the Objective-C runtime reads: 2 is
    // a class whose instances Swift counts itself.
    constexpr uint32_t kSwiftFlags = kClassData + 4, kSwiftCounts = 2;
    const uint32_t meta = swiftMetadataFor(cls);
    if (!meta || memory_.regionEnd(meta) < static_cast<uint64_t>(meta) + kSwiftFlags + 4 ||
        (memory_.read<uint32_t>(meta + kSwiftFlags) & kSwiftCounts))
        return 0;
    for (Class up = class_getSuperclass((Class)cls); up; up = class_getSuperclass(up)) {
        auto own = synthesised_guest_.find((const void*)up);
        if (own == synthesised_guest_.end() || !own->second) return 0;
        if (swiftMetadataFor((const void*)up)) {
            if (fixed_slide_.count((const void*)up)) return guestDeclaredSize((const void*)up);
            continue;
        }
        unsigned n = 0;
        free(class_copyIvarList(up, &n));
        if (!n) continue;
        return guestLayoutIsFixed((const void*)up) ? guestDeclaredSize((const void*)up)
                                                   : static_cast<uint32_t>(class_getInstanceSize(up));
    }
    return 0;
}

uint32_t ObjCBridge::guestShellFor(void* obj) {
    auto it = object_shells_.find(obj);
    if (it != object_shells_.end()) {
        // Still the shell it was made as. Its first word is this side's
        // construction and nothing on either side is entitled to change it,
        // so a different value there means somebody wrote over a shell that
        // is still in use -- and what the guest reads next is a class chain
        // starting at whatever they left: libswiftCore walking a superclass
        // chain off a shell for __NSCFString whose first word has become zero.
        //
        // Put back rather than only reported. The right value is known, the
        // guest is about to read it, and a shell with the wrong isa has no
        // use anybody could want.
        const uint32_t shell = it->second;
        auto was = shell_isa_.find(shell);
        if (was != shell_isa_.end() &&
            memory_.isMapped(shell) &&
            static_cast<uint64_t>(shell) + 4 <= memory_.regionEnd(shell) &&
            memory_.read<uint32_t>(shell) != was->second) {
            static uint32_t overwritten = 0;
            if (++overwritten <= 20) {
                auto nm = shell_names_.find(shell);
                NSLog(@"ios32: the shell at %#x (for %s) had %#x where its isa "
                      @"should be; %#x put back",
                      shell, nm == shell_names_.end() ? "?" : nm->second.c_str(),
                      memory_.read<uint32_t>(shell), was->second);
            }
            memory_.write<uint32_t>(shell, was->second);
        }
        return shell;
    }
    const void* cls = nativeClassOf(obj);
    // A tagged pointer has no isa to validate, so nativeClassOf answers null
    // for one -- and the fallthrough was a raw handle, which Swift's dynamic
    // cast walked as memory: enumerating a dictionary whose key was a tagged
    // string ended inside swift_getClass on 0xe00000b4. The class is asked of
    // the runtime directly, which for a tagged pointer reads bits, not memory;
    // the shell the guest walks is this side's construction either way.
    if (!cls && reinterpret_cast<uintptr_t>(obj) >> 63) {
        cls = (const void*)object_getClass((id)obj);
    }
    if (!cls || !isRegisteredClass(cls)) return 0;
    // Except a pool, which raises rather than being retained -- and this
    // function retains at the end of it, two lines that run before handleFor's
    // guard is ever reached. Declining is the whole fix: handleFor carries on
    // to the path that already knows about pools, and nothing is lost, because
    // a pool is not an object anybody reads as memory. No Swift guest has hit
    // this yet; a guest counted as one when a dylib was injected beside it did,
    // and the guard belongs here whether or not that counting is right.
    {
        static Class pool_class = objc_getClass("NSAutoreleasePool");
        if (classDescendsFrom(cls, pool_class)) return 0;
    }
    // An instance of one of the guest's own classes is read by the guest as
    // its own object, so it is given its own class_t rather than a shadow of
    // the stand-in -- Swift's inline dispatch loads the first word and walks
    // it, and a shadow leads it to a description this side wrote. The size
    // comes from the same place, because that is what the guest believes the
    // object is.
    uint32_t isa = 0;
    uint32_t bytes = 16;
    auto own = synthesised_guest_.find(cls);
    // Core Data's own subclass of a guest's managed object class -- it makes
    // one per entity, named Entity_Entity_ -- is the guest's class as far
    // as the guest is concerned: its instances carry the guest's ivars and no
    // others. The guest's class_t, and room for its ivars wherever this side
    // relocated them, which is past the host superclass's own.
    const void* guest_cls = cls;
    if (own == synthesised_guest_.end() && managedObjectOfAGuestClass(cls)) {
        for (Class up = class_getSuperclass((Class)cls); up; up = class_getSuperclass(up)) {
            auto found = synthesised_guest_.find((const void*)up);
            if (found == synthesised_guest_.end()) continue;
            own = found;
            guest_cls = (const void*)up;
            break;
        }
    }
    if (own != synthesised_guest_.end()) {
        isa = own->second;
        if (const uint32_t declared = guestDeclaredSize(guest_cls)) bytes = declared;
        if (managedObjectOfAGuestClass(cls)) {
            bytes = std::max<uint32_t>(
                bytes, static_cast<uint32_t>(class_getInstanceSize((Class)guest_cls)));
        }
    }
    if (!isa) {
        isa = guestShadowClass(const_cast<void*>(cls));
        if (!isa) return 0;
        // What the shadow tells the guest the object is. Sixteen bytes was a
        // guess that held only while nothing read past the fourth word, and
        // Swift reading `count` off a shell faulted at +0x14 the moment one
        // did. An object as big as it says it is answers zero instead.
        bytes = memory_.read<uint32_t>(isa + 28);
        // A thread the framework made, which the guest reads its own thread
        // class's ivars off: that class's room, not NSThread's. See
        // handleFor.
        bytes = std::max(bytes, plainThreadShellBytes(cls));
    }
    // Below four words there is nothing to be an object, and a size read out
    // of guest memory is not trusted to be sane. The ceiling is above every
    // real class -- UIViewController is under 500 bytes -- so the shell and
    // what the class says about itself can only disagree for a number that
    // was never an instance size.
    if (bytes < 16 || bytes > 4096) bytes = 16;
    const uint32_t shell = allocGuest(bytes);
    if (!shell) return 0;
    for (uint32_t off = 0; off < bytes; off += 4) memory_.write<uint32_t>(shell + off, 0);
    memory_.write<uint32_t>(shell, isa);
    // Registered before anything is sent, because `retain` on a guest class is
    // a guest method: it enters the interpreter through a trampoline, and the
    // first thing that does with `self` is ask for a handle -- which arrives
    // back here, finds no shell yet, builds another and retains again. The
    // stack ran to the guard page and the report said only "Could not
    // determine thread index for stack guard region", with a thousand frames
    // of handleFor -> guestShellFor -> trampolineCall between it and anything
    // that named the object. The shell's four words are written above, so a
    // re-entrant lookup finds a complete one.
    object_shells_[obj] = shell;
    shell_objects_[shell] = obj;
    shell_names_[shell] = class_getName((Class)cls);
    shell_isa_[shell] = isa;
    // A shell stands for a *host* object. An instance of a class this side
    // synthesised is the guest's own and belongs in the guest window, where
    // handleFor answers with its address and never reaches here -- so one
    // arriving here is a guest object that was allocated on the native heap,
    // and a Swift guest will read the sixteen bytes of this shell as if they
    // were its own object. That is what `count` faulting at 0x100c52b4 on a
    // shell for ios32_..._swift_900 is, and where it was made is the half of
    // the question the address alone does not answer.
    if (synthesised_classes_.count(cls)) {
        static uint32_t wrong = 0;
        if (++wrong <= 20) {
            // Named by the framework that did the allocating, which is the
            // nearest superclass this side owns: +allocWithZone: is where the
            // guest window is handed out, and a framework that builds its own
            // instances -- Core Data's does, which is why a guest's managed
            // object classes arrive here -- never goes through it. That case is
            // not a mistake and the shell is the right answer for it, since
            // such a class holds its state in the framework and reaches it by
            // sending. Which framework is the half of the question the address
            // alone does not answer.
            Class up = class_getSuperclass((Class)cls);
            while (up && synthesised_classes_.count((const void*)up)) {
                up = class_getSuperclass(up);
            }
            NSLog(@"ios32: a shell was made for %s, one of the guest's own "
                  @"classes: the instance at %p is on the native heap, where "
                  @"%s put it rather than +allocWithZone:",
                  class_getName((Class)cls), obj,
                  up ? class_getName(up) : "something");
        }
    }
    // The table owns a reference, for the same reason the handle table does:
    // the guest holding this is invisible to the native runtime. Two of them,
    // for the same reason the handle table now holds two -- see there.
    [(id)obj retain];
    [(id)obj retain];
    return shell;
}

uint32_t ObjCBridge::guestShadowClass(void* cls_v) {
    if (!cls_v) return 0;
    auto it = shadow_classes_.find(cls_v);
    if (it != shadow_classes_.end()) return it->second;

    Class cls = (Class)cls_v;
    const uint32_t ro = allocGuest(40);
    // A full swift_class_t, not just the five ObjC words. Swift's demangler
    // takes any class metadata to its `description` field at +0x2C without a
    // glance at whether the class is Swift's -- `_swift_buildDemanglingForMetadata`
    // jumps by kind and the Class arm's first instruction is that load -- so a
    // 20-byte shadow put whatever the next allocation held into a descriptor
    // pointer, and the name walk strlen'd address four.
    const uint32_t shadow = allocGuest(48);
    if (!ro || !shadow) return 0;
    // Before the superclass, so a cycle in the chain cannot recurse for ever.
    shadow_classes_[cls_v] = shadow;
    shadow_addrs_.insert(shadow);
    guest_classes_[shadow] = cls_v;

    const uint32_t size = static_cast<uint32_t>(class_getInstanceSize(cls));
    Class super = class_getSuperclass(cls);
    memory_.write<uint32_t>(ro, 0);                    // flags
    memory_.write<uint32_t>(ro + kRoInstanceStart, super ? static_cast<uint32_t>(class_getInstanceSize(super)) : 0);
    memory_.write<uint32_t>(ro + kRoInstanceSize, size);
    memory_.write<uint32_t>(ro + 12, 0);               // ivarLayout
    memory_.write<uint32_t>(ro + kRoName, guestCString(class_getName(cls)));
    for (uint32_t off = kRoMethods; off < 40; off += 4) memory_.write<uint32_t>(ro + off, 0);

    memory_.write<uint32_t>(shadow, 0);                // isa: no metaclass to walk
    // Above a host class the framework made under one of the guest's own --
    // Core Data's dynamic subclass for an entity, KVO's NSKVONotifying_ -- is
    // the guest's class itself, not a shadow of it: Swift's cast walks this
    // chain comparing class pointers against the guest's own metadata. A fetch
    // that answers managed objects whose chain never reaches the guest's class
    // ends an `as!` cast of the array on "NSArray element failed to match the
    // Swift Array Element type".
    uint32_t up = 0;
    if (super) {
        auto own = synthesised_guest_.find((const void*)super);
        up = own != synthesised_guest_.end() && own->second ? own->second
                                                            : guestShadowClass((void*)super);
    }
    memory_.write<uint32_t>(shadow + kClassSuperclass, up);
    memory_.write<uint32_t>(shadow + 8, 0);            // cache
    memory_.write<uint32_t>(shadow + 12, 0);           // vtable
    memory_.write<uint32_t>(shadow + kClassData, ro);
    // The Swift fields, filled the way the demangler will read them. The
    // descriptor needs exactly two things: a mangled name at +4 -- strlen'd
    // before anything is checked -- and a zero at +0x24 where a generic
    // class would count its parameters. `CSo<len><name>` is the era's
    // mangling for a class imported from Objective-C, which every class this
    // side owns is, as far as the guest can be told; a demangler that reads
    // it produces the class's own name, and one that rejects it has a null
    // check on the path it takes instead.
    memory_.write<uint32_t>(shadow + 20, 0);           // flags
    memory_.write<uint32_t>(shadow + 24, 0);           // instanceAddressOffset
    memory_.write<uint32_t>(shadow + 28, size);        // instanceSize
    memory_.write<uint32_t>(shadow + 32, 0);           // alignMask, reserved
    memory_.write<uint32_t>(shadow + 36, 48);          // classSize
    memory_.write<uint32_t>(shadow + 40, 0);           // classAddressOffset
    const uint32_t desc = allocGuest(0x28);
    if (desc) {
        // The whole of it, because a recycled block arrives as its last owner
        // left it, and every field but the name must read as zero.
        for (uint32_t off = 0; off < 0x28; off += 4) {
            memory_.write<uint32_t>(desc + off, 0);
        }
        const char* name = class_getName(cls);
        std::string mangled =
            "CSo" + std::to_string(strlen(name)) + name;
        memory_.write<uint32_t>(desc + 4, guestCString(mangled.c_str()));
    }
    memory_.write<uint32_t>(shadow + 44, desc);        // description
    return shadow;
}

// See materialiseClass, where the reason is: key-value coding cannot read an
// ivar registered opaque, and these answer for it out of the guest's word.
void ObjCBridge::addUndefinedKeyFallback(void* cls_v) {
    Class cls = (Class)cls_v;
    auto onlyFoundations = [&](const char* name) {
        SEL s = sel_registerName(name);
        Method mine = class_getInstanceMethod(cls, s);
        Method base = class_getInstanceMethod([NSObject class], s);
        return !mine || !base ||
               method_getImplementation(mine) == method_getImplementation(base);
    };
    if (onlyFoundations("setValue:forUndefinedKey:")) {
        class_addMethod(cls, sel_registerName("setValue:forUndefinedKey:"),
                        (IMP)guestSetUndefinedKey, "v@:@@");
    }
    if (onlyFoundations("valueForUndefinedKey:")) {
        class_addMethod(cls, sel_registerName("valueForUndefinedKey:"),
                        (IMP)guestUndefinedKey, "@@:@");
    }
}

// A framework class's ivar, reached by the guest's own code.
//
// `_OBJC_IVAR_$_UISegmentedControl._delegate` is a symbol the frameworks of
// the guest's day exported, and a subclass compiled against them could name a
// superclass's ivar outright: `self->_delegate = d` is a load of that symbol's
// word and a store at self plus it. Nothing here bound such a symbol, an
// unbound data symbol is a zero-filled page, and so the offset read as zero --
// the store went over the instance's isa. The object was not an object from
// then on: it could not be added to a view, none of its class's selectors
// were known on it, and the pool that released it took the process down.
//
// The framework's own ivar is not somewhere the guest can be sent. It is at
// another offset here and another width, and the frameworks have since
// renamed or dropped most of what they once exported. So the guest is given
// room of its own instead: every class of the guest's that descends from the
// framework class carries a block of bytes past its native superclass, and
// the symbol's word is the offset of a slot in it. The store and the load
// then agree with each other, which is all that code compiled against a
// private layout can be promised.
//
// One offset has to serve every such class, because the code that reads the
// symbol is shared: a category method or an inherited one runs on whichever
// subclass it is sent to. So the room starts past the largest native
// superclass any of the image's classes below a named framework class has,
// and each of them is padded out to there -- see addFrameworkIvarRoom.
//
// What this cannot do is named in the two lines it logs. The framework never
// sees what the guest stores, and the guest never sees what the framework
// keeps. And an instance the framework made for itself has no such room: the
// guest holds a handle to it rather than an address, so the same arithmetic
// lands in the handle page and not in the object.
uint32_t ObjCBridge::frameworkIvarCell(const std::string& symbol) {
    static const char kPrefix[] = "_OBJC_IVAR_$_";
    constexpr size_t kPrefixLen = sizeof kPrefix - 1;
    if (symbol.compare(0, kPrefixLen, kPrefix) != 0) return 0;
    const size_t dot = symbol.find('.', kPrefixLen);
    if (dot == std::string::npos || dot == kPrefixLen || dot + 1 >= symbol.size())
        return 0;
    const std::string cls_name = symbol.substr(kPrefixLen, dot - kPrefixLen);
    const std::string ivar = symbol.substr(dot + 1);
    Class owner = objc_getClass(cls_name.c_str());
    // A framework's class, under its own name: not one of the guest's, which
    // the lookup can answer with where an earlier launch left it registered.
    if (!owner || isSynthesisedClass((const void*)owner) ||
        cls_name != class_getName(owner))
        return 0;
    const std::string key = cls_name + "." + ivar;
    for (const FrameworkIvarImport& known : framework_ivar_imports_)
        if (known.key == key) return known.cell;
    const uint32_t cell = allocGuest(4);
    if (!cell) return 0;
    // Zero until laid out, and zero for good where the ivar is the isa: that
    // one is the first word on both sides.
    memory_.write<uint32_t>(cell, 0);
    if (ivar != "isa")
        framework_ivar_imports_.push_back({key, (const void*)owner, cell});
    return cell;
}

// How much room one framework ivar is given. The guest's own size for it is
// not written anywhere the guest carries -- the symbol is a name and an
// offset -- so this is generous instead: thirty-two bytes holds a pointer, a
// rect and a transform's worth of floats, and where the framework still has an
// ivar of that name whose type is larger here than that, as much as it takes.
static uint32_t frameworkIvarRoom(Class owner, const std::string& ivar) {
    NSUInteger size = 0;
    if (Ivar iv = class_getInstanceVariable(owner, ivar.c_str())) {
        const char* type = ivar_getTypeEncoding(iv);
        if (type && (type[0] == '{' || type[0] == '[' || type[0] == '(')) {
            @try {
                NSGetSizeAndAlignment(type, &size, nullptr);
            } @catch (id) {
                size = 0;
            }
        }
    }
    constexpr NSUInteger kLeast = 32, kMost = 1024;
    size = std::min(std::max(size, kLeast), kMost);
    return static_cast<uint32_t>((size + 7) & ~static_cast<NSUInteger>(7));
}

void ObjCBridge::layOutFrameworkIvars() {
    if (framework_ivar_imports_.empty()) return;
    ClassRealm::FrameworkIvars& plan = g_realms[guest_bundle_path_].framework_ivars;
    auto owned = [&](const void* cls) {
        for (const FrameworkIvarImport& imp : framework_ivar_imports_)
            if (classDescendsFrom(cls, (Class)imp.owner)) return true;
        return false;
    };
    if (!plan.base) {
        size_t base = 0;
        for (const FrameworkIvarImport& imp : framework_ivar_imports_)
            base = std::max(base, class_getInstanceSize((Class)imp.owner));
        // Every class the image lists, followed up to the first class that is
        // not the guest's: the superclass field of that one is the handle the
        // class binding wrote. Read rather than asked, because none of these
        // classes has been made yet.
        for (const auto& [image, slide] : loader_.images()) {
            const ImageSection* list = image->findSection("__DATA", "__objc_classlist");
            for (uint32_t i = 0; list && i < list->size / 4; ++i) {
                uint32_t at = memory_.read<uint32_t>(list->addr + slide + i * 4);
                for (int depth = 0; depth < 64; ++depth) {
                    if (!at || isHandle(at) || !memory_.isMapped(at) ||
                        static_cast<uint64_t>(at) + kClassSuperclass + 4 >
                            memory_.regionEnd(at))
                        break;
                    at = memory_.read<uint32_t>(at + kClassSuperclass);
                }
                Class native = isHandle(at) ? (Class)objectFor(at) : nil;
                if (native && object_isClass((id)native) && owned((const void*)native))
                    base = std::max(base, class_getInstanceSize(native));
            }
        }
        plan.base = static_cast<uint32_t>((base + 7) & ~static_cast<size_t>(7));
    }
    for (const FrameworkIvarImport& imp : framework_ivar_imports_) {
        auto known = plan.at.find(imp.key);
        if (known == plan.at.end()) {
            const size_t dot = imp.key.find('.');
            const std::string cls_name = imp.key.substr(0, dot);
            const std::string ivar = imp.key.substr(dot + 1);
            // The classes already made are as big as they will ever be.
            if (plan.carried) {
                NSLog(@"ios32: the guest reaches %s's %s directly, and its classes "
                      @"were made before that was known; the offset stays zero",
                      cls_name.c_str(), ivar.c_str());
                continue;
            }
            known = plan.at.emplace(imp.key, plan.base + plan.size).first;
            plan.size += frameworkIvarRoom((Class)imp.owner, ivar);
            if (std::find(plan.owners.begin(), plan.owners.end(), imp.owner) ==
                plan.owners.end())
                plan.owners.push_back(imp.owner);
            NSLog(@"ios32: the guest reaches %s's %s directly; it gets a slot of "
                  @"its own at +%u, which the framework neither reads nor fills",
                  cls_name.c_str(), ivar.c_str(), known->second);
        }
        memory_.write<uint32_t>(imp.cell, known->second);
    }
}

// The room itself, on a class of the guest's whose superclass is not: every
// class below it inherits the bytes. Padded from where the native superclass
// ends to where the room starts, so that the one offset in the symbol's cell
// is right whichever of the guest's classes the instance is.
void ObjCBridge::addFrameworkIvarRoom(void* cls_v, void* native_super) {
    Class cls = (Class)cls_v, super = (Class)native_super;
    ClassRealm::FrameworkIvars& plan = g_realms[guest_bundle_path_].framework_ivars;
    if (!plan.base || !plan.size || !cls || !super) return;
    bool owned = false;
    for (const void* owner : plan.owners)
        owned = owned || classDescendsFrom((const void*)super, (Class)owner);
    if (!owned) return;
    const size_t ends = class_getInstanceSize(super);
    if (ends > plan.base) {
        // A class from an image loaded after the room was placed, under a
        // native class larger than any the placing saw.
        NSLog(@"ios32: %s is below %s, which is %zu bytes; the framework ivars "
              @"the guest reaches directly start at +%u and it cannot carry them",
              class_getName(cls), class_getName(super), ends, plan.base);
        return;
    }
    const size_t bytes = plan.base + plan.size - ends;
    const std::string enc = "[" + std::to_string(bytes) + "c]";
    // Aligned to a host word, which is where class_getInstanceSize ends.
    if (class_addIvar(cls, "ios32_framework_ivars", bytes, 3, enc.c_str()))
        plan.carried = true;
}

void* ObjCBridge::materialiseClass(uint32_t guest_class, const Image& img, int depth) {
    if (!guest_class) return nullptr;
    if (depth > 32) {
        if (getenv("IOS32_CLASSWATCH"))
            NSLog(@"ios32: class %#x refused: its superclass chain is too deep",
                  guest_class);
        return nullptr;
    }
    auto it = guest_classes_.find(guest_class);
    if (it != guest_classes_.end()) return it->second;

    // Why a class was refused, which the count alone never says. A Swift app
    // can have every one of its own classes refused; the list names them and
    // nothing says what about them is wrong.
    static const bool watch = getenv("IOS32_CLASSWATCH") != nullptr;
    auto refuse = [&](const char* why) -> void* {
        if (__builtin_expect(watch, 0)) {
            // A trap here is the interesting case: it means a class this app
            // inherits from was never bound to anything, and the name of the
            // import says which.
            const char* sym = "";
            if (Loader::isTrap(guest_class)) {
                const uint32_t idx = loader_.importIndexForTrap(guest_class);
                if (idx < loader_.imports().size())
                    sym = loader_.imports()[idx].symbol.c_str();
            }
            NSLog(@"ios32: class %#x refused: %s%s%s", guest_class, why,
                  *sym ? " -- " : "", sym);
        }
        return nullptr;
    };
    // Before any field of it is read: the address itself has to be one the
    // guest window can answer. Everything below assumes it can, and the walk
    // arrives here with words nobody vouched for -- a superclass field is
    // whatever the class_t holds, and one that holds a handle-shaped number
    // past the end of the handle table is a host SIGBUS.
    if (!memory_.isMapped(guest_class) ||
        static_cast<uint64_t>(guest_class) + kClassData + 4 >
            memory_.regionEnd(guest_class))
        return refuse("it is not a mapped class_t");
    // The low bits of the data pointer say whether the runtime that made this
    // class was Swift's. Its metadata carries fields past the ObjC prefix that
    // this side must read but never write.
    const uint32_t data_field = memory_.read<uint32_t>(guest_class + kClassData);
    const bool swift_class = (data_field & 3u) != 0;
    uint32_t ro = data_field & ~3u;
    // Whole, not just its first word. A Swift class in __objc_classlist is a
    // swift_class_t, whose fields past the ObjC prefix are not a class_ro_t at
    // all, so what this reads as one is whatever the metadata happened to hold
    // -- and the walks below then follow it, to a SIGBUS several megabytes past
    // the end of the image before a single guest instruction has run.
    if (!memory_.isMapped(ro) || ro + kRoIvars + 4 > memory_.regionEnd(ro))
        return refuse("its class_ro_t is not a mapped one");
    std::string name = guestString(memory_.read<uint32_t>(ro + kRoName));
    // A class Swift built at run time keeps its name in the nominal type
    // descriptor, not in the class_ro_t the Objective-C side reads -- so the
    // name field is empty and refusing on it refused the class. One is made
    // here from the address it lives at, which is unique and stable for as
    // long as the session is: nothing outside this process ever sees it, and
    // what the guest compares against is the class pointer, not the name.
    if (name.empty()) {
        // With this session's ordinal in it, because the address is unique
        // and stable only *within* a session and the class outlives one.
        //
        // A class made from an address in the image is the same class next
        // launch, and reusing it is the whole point of the branch below. A
        // class Swift instantiated at run time is not: it lives in the mmap
        // arena, where the second guest's allocations need not fall the same
        // way, and 0x90007020 may be a completely different generic. Without
        // the ordinal, synthesiseClass found "a class this app has already
        // been given" and handed the second guest the first one's ivar
        // layout, size and superclass -- so an app launched once and then died
        // on the launch after it, reading past a shell sized for a type it was
        // not.
        char made[48];
        snprintf(made, sizeof made, "swift_s%u_%08x", session_, guest_class);
        name = made;
    }

    // A class this app has already been given, on an earlier launch. Everything
    // below is still read out of the guest's class_t: the ivar offset globals
    // and the method addresses belong to this session's copy of the image, and
    // that copy is the one the guest is about to run.
    //
    // Unless it was built at run time, in which case the address is not a name
    // for anything. A class compiled into the image is at the same address
    // next launch and reusing it is the whole point of this table; a class
    // Swift instantiated lives in the mmap arena or the guest heap, where the
    // second guest's allocations need not fall the same way, and 0x90007020
    // may be a completely different generic. Keyed by address, this table said
    // yes about it -- so the naming rule below, which does stamp the session
    // into such a name, was never reached at all, and the second launch was
    // handed the first launch's ivar layout, size and superclass. It died
    // reading past a shell sized for a type it was not, with the log naming the
    // class it thought it had as `swift_s1_...` on session two.
    ClassRealm& realm = *static_cast<ClassRealm*>(class_realm_);
    // "At run time" is "in no image", and not "above the object heap's base":
    // malloc hands out blocks below that now (see kLowMallocBase), and a class
    // Swift laid out in one of those would have been taken for an image's.
    const bool made_at_run_time = pastEveryImage(guest_class);
    auto known = made_at_run_time ? realm.classes.end()
                                  : realm.classes.find(guest_class);
    Class cls = known == realm.classes.end() ? nil : (Class)known->second;
    const bool fresh = cls == nil;

    // A class kept from an earlier launch has its guest superclass made for
    // this session before anything is asked about the class itself, as a
    // fresh one has. The class list is not in order of descent, and a class
    // listed before the one it descends from was, on a first launch, the
    // reason that one was made early: everything further down that asks what
    // a guest class above this one answers for itself -- guest_owns, the
    // titled sections, the pressable view, the method lists addGuestMethods
    // reads -- found it in this session's set. A kept class skipped the walk,
    // so on a second launch the class above was still nobody's when the
    // question was asked, the answer was "not the guest's", and -loadView was
    // added over a controller that inherits the guest's own. The class
    // outlives the session and stayed shadowed for every launch after it.
    //
    // Only a superclass that is a guest class_t: a handle names a framework
    // class and there is nothing to make. Bounded by the same depth, and what
    // it answers is not needed -- the class keeps the superclass it was
    // allocated under.
    //
    // IOS32_REUSED_SUPER_FIRST=0 is the order as it was, for m32run
    // --relaunchorder.
    if (!fresh) {
        static const bool super_first = [] {
            const char* v = getenv("IOS32_REUSED_SUPER_FIRST");
            return !(v && strcmp(v, "0") == 0);
        }();
        const uint32_t kept_super = memory_.read<uint32_t>(guest_class + kClassSuperclass);
        if (super_first && kept_super && !isHandle(kept_super))
            materialiseClass(kept_super, img, depth + 1);
    }

    if (fresh) {
        // The superclass field is either a handle the class binding wrote (an
        // external framework class) or another guest class_t in this image.
        uint32_t super_field = memory_.read<uint32_t>(guest_class + kClassSuperclass);
        Class super = nil;
        if (isHandle(super_field)) {
            super = (Class)objectFor(super_field);
        } else if (super_field) {
            super = (Class)materialiseClass(super_field, img, depth + 1);
        } else {
            // Not a failure: a zero superclass field is a root class. Swift
            // has one -- SwiftObject, which every class in libswiftCore
            // descends from -- and refusing it refused all 104 of them with
            // it. The guest's own array storage was then a class this side
            // had never heard of, so the send that asked it for its class
            // found guest bytes and the launch ended there.
            //
            // Rooted at NSObject rather than made a root of its own: the host
            // runtime has to be able to retain, release and describe an
            // instance, and a real root class would have only the methods the
            // guest declares. The guest's own are added over the top and win
            // wherever it declares one.
            super = [NSObject class];
        }
        if (!super) {
            // The field's raw value, and the name this class would have had:
            // which template carried the poison is the whole question when the
            // walk got here from an instantiation rather than a classlist.
            if (__builtin_expect(watch, 0)) {
                NSLog(@"ios32: class %s (%#x): superclass field %#x",
                      name.c_str(), guest_class, super_field);
            }
            return refuse("its superclass could not be made");
        }
        // Swift walks this field as memory rather than messaging what it
        // names, and a handle has no memory behind it: libswiftCore read
        // `data` sixteen bytes into one and faulted. A class of its own gets
        // a guest-readable stand-in written back into the field, so the walk
        // finds a class_t laid out the way its compiled code expects.
        if (swift_class && isHandle(super_field) &&
            memory_.isWritable(guest_class + kClassSuperclass)) {
            if (uint32_t shadow = guestShadowClass((void*)super)) {
                memory_.write<uint32_t>(guest_class + kClassSuperclass, shadow);
            }
        }

        // Never the guest's own name, even where nothing else has claimed it.
        // The runtime answers by name for the whole process, and the guest's
        // name has to mean whichever session is running -- which it cannot if
        // the first session to want it takes it. It is left unregistered and
        // answered by the hook instead.
        //
        // The registered name says which app it belongs to, rather than which
        // app got here first. Numbering the second claimant -- `ios32_2_` --
        // was enough while nothing outside this process read the name, and
        // NSKeyedArchiver reads it: the archiver asks the runtime, not this
        // bridge, so what lands in a save file is the *registered* name.
        //
        // Two apps with the same class names are the case: one a near-identical
        // build of the other. Archived in a process where it ran first, an
        // app's save file names the unnumbered class; launched in a later
        // process after the other, that name belongs to the other, and its own
        // unarchive resolves to another app's class whose trampolines lead into
        // a session that has ended. Every `initWithCoder:` then fails with
        // "session has been shut down", `decodeObjectForKey:` answers nil, and
        // the decode it was driving never completes. Launched first it worked,
        // which is what named the cause.
        //
        // So the name is a function of the app and of nothing else: stable
        // across processes, independent of launch order, and unique without
        // having to ask what is already registered. The loop stays as a
        // backstop for two apps whose directory names reduce to the same slug.
        // A class of this name already made. Swift instantiates the same
        // generic again at a new address every time it needs one, and each
        // arrived here as a class this side had never seen -- so each took
        // another numbered name, and after sixty-four of them there were none
        // left and the class was refused. They are the same class; the guest
        // address is just where this instantiation happens to live.
        // Only a class that really is the same one: its parent must match.
        // Swift's run-time generics carry names this side cannot always read
        // whole, and two different generics whose names collide are not one
        // class -- a dictionary storage took an *array* storage's synthesised
        // class this way, wore its chain, and CoreBluetooth's option lookup
        // raised "objectForKeyedSubscript: unrecognized" on what was really a
        // dictionary. A name match with a different superclass falls through
        // to the numbered registration instead.
        //
        // And only a class made at run time. Two classes compiled into the
        // image under one name -- two copies of a common helper, each with its
        // own ivars, from two libraries -- are two classes on a device too:
        // each classref names its own class_t. Taken for one, the second was
        // never registered, its ivar offset globals kept the guest's own
        // values, and one of them, 4, sent a property's store into the isa of
        // every instance.
        if (void* existing = made_at_run_time ? classForGuestName(name) : nullptr) {
            if (class_getSuperclass((Class)existing) == super) {
                guest_classes_[guest_class] = existing;
                realm.classes[guest_class] = existing;
                return existing;
            }
        }
        // Bounded, because it is a backstop and not a search. Left open it
        // is a loop with nothing to stop it: a Swift app reaches it with names
        // this side invents for Swift's run-time classes, and the launch sits
        // in objc_getClass with the turn in its hand and every other thread
        // waiting on the bridge -- which reads exactly like a deadlock and is
        // not one. Two apps whose slugs collide are what the numbering is for,
        // and sixty-four of them is more than have ever existed.
        const std::string prefix = classPrefix();
        std::string reg_name = prefix + name;
        // Registered, and only registered: see g_registered_only.
        auto taken = [](const std::string& n) { return classNameIsRegistered(n.c_str()); };
        for (int n = 2; n < 64 && taken(reg_name); ++n) {
            reg_name = prefix + std::to_string(n) + "_" + name;
        }
        if (taken(reg_name)) {
            // The numbered backstop was sized for two apps whose slugs
            // collide, not for a generic instantiated dozens of times under a
            // name this side cannot read whole -- a guest can fill all sixty-four
            // with dictionary storages named alike, and the sixty-fifth crossed
            // as an opaque stand-in that answered no dictionary question. The
            // address is unique and stable for the session, so it is the name
            // of last resort, the same one a class with no name at all gets.
            char unique[48];
            snprintf(unique, sizeof unique, "swift_s%u_%08x", session_,
                     guest_class);
            name = unique;
            reg_name = prefix + name;
            if (taken(reg_name)) {
                return refuse("no unused name is left for it");
            }
        }

        cls = allocateClassPairAsRegistered(super, reg_name.c_str(), 0);
        if (!cls) return refuse("the runtime would not allocate a class pair");
        // Ahead of the guest's own ivars, and only below a class that is not
        // the guest's: a class below one of its own inherits the room. Not a
        // Swift class, whose instances are laid out by its own metadata.
        if (!swift_class && isHandle(super_field))
            addFrameworkIvarRoom((void*)cls, (void*)super);
    }
    // Where the collision loop had to settle for another name, `objc_getClass(
    // guest name)` finds the other app's class, so the guest name is resolved
    // through here.
    //
    // The first of two image classes sharing a name keeps it, as the first
    // registered keeps a name in the guest's own runtime; the second answers
    // through its classrefs, which name its class_t.
    if (made_at_run_time || !classes_by_guest_name_.count(name))
        classes_by_guest_name_[name] = (void*)cls;
    // And under the name the guest is told this class has. A Swift class is
    // registered by the runtime under `Module.Class` rather than the mangling
    // in the binary -- see demangledSwiftClassName -- so a guest that reads a
    // class name back and looks it up again must find the same class. Realm
    // does exactly that: it puts the demangled name in its schema and asks for
    // the class by it when it materialises a row.
    const std::string shown = demangledSwiftClassName(name);
    if (shown != name) classes_by_guest_name_[shown] = (void*)cls;

    // Append the guest's own ivars. Offsets come out different from the guest's
    // because the native superclass is a different size; the guest reads its
    // offsets from _OBJC_IVAR_$_* globals at run time, so rewriting those with
    // the native values is enough to keep direct ivar access working. An
    // inherited class already has the ivars and only wants the globals written.
    uint32_t ivars = memory_.read<uint32_t>(ro + kRoIvars);
    // The offset global to rewrite, the name to find it under, and what the
    // guest said it holds -- the last because the class itself will not be
    // able to say; see the encoding below and holdsObject().
    struct AddedIvar {
        uint32_t off_ptr;
        std::string name;
        bool object;
        std::string type;  // the guest's own encoding, for ivar_getTypeEncoding
        // The host ivar that holds it, which is its own unless it is a
        // bitfield sharing its storage with the one before; see below.
        std::string host_name;
        // Where the guest's own layout put it; UINT32_MAX where its global
        // could not be read.
        uint32_t guest_at;
        // Its alignment in bytes, as the guest's runtime reads it: ~0 is a
        // word.
        uint32_t align_bytes;
    };
    std::vector<AddedIvar> added;
    if (ivars && memory_.isMapped(ivars) && ivars + 8 <= memory_.regionEnd(ivars)) {
        uint32_t entsize = memory_.read<uint32_t>(ivars);
        uint32_t count = memory_.read<uint32_t>(ivars + 4);
        if (entsize == 0) entsize = kIvarSize;
        // The count is the guest's word for how many follow, and a word read
        // out of something that is not an ivar_list_t says any number it
        // likes. Walking to the end of the region the list starts in is the
        // only bound this side can be sure of.
        const uint32_t list_end = memory_.regionEnd(ivars);
        // Bitfields share their storage: two `b1` ivars at one offset are two
        // bits of one byte. Each still has an offset global of its own, and
        // both have to come out naming the same host byte. Keyed by the
        // offset the guest's own layout gave them, which is what their globals
        // hold until they are rewritten below.
        uint32_t bits_at = UINT32_MAX;
        std::string bits_host;
        for (uint32_t i = 0; i < count; ++i) {
            uint32_t iv = ivars + 8 + i * entsize;
            if (iv < ivars || iv + kIvarSize > list_end) break;
            uint32_t off_ptr = memory_.read<uint32_t>(iv);
            std::string iname = guestString(memory_.read<uint32_t>(iv + 4));
            std::string itype = guestString(memory_.read<uint32_t>(iv + 8));
            const uint32_t align_raw = memory_.read<uint32_t>(iv + 12);
            uint32_t isize = memory_.read<uint32_t>(iv + 16);
            if (iname.empty() || isize == 0) continue;
            // `@`, or `@"UIImageView"`. A block -- `@?` -- is an object to the
            // compiler and not to anything here: what the guest keeps in one
            // is its own literal, which objectFor would read as an address.
            const bool object = isize == 4 && !itype.empty() && itype[0] == '@' &&
                                itype.compare(0, 2, "@?") != 0;
            // ~0 is the compiler saying it does not know, which is what it says
            // for a bitfield. Truncated to a byte it read as 255, and the
            // runtime aligned the ivar to 1 << 255 -- 1 << 31 on its way to the
            // shift -- so a cocos2d node had isTransformDirty_ at 0x80000000
            // and its first -[CCNode init] wrote 2 GB past the object. A
            // bitfield is byte storage; anything else unknown is given its own
            // size's alignment, up to a guest word.
            const bool bitfield = !itype.empty() && itype[0] == 'b';
            const uint32_t align_bytes = align_raw == UINT32_MAX ? 4u
                                         : align_raw < 31        ? 1u << align_raw
                                                                 : 4u;
            uint8_t align = static_cast<uint8_t>(align_raw);
            if (align_raw == UINT32_MAX)
                align = bitfield ? 0 : isize >= 4 ? 2 : isize >= 2 ? 1 : 0;
            const uint32_t guest_at = off_ptr && memory_.isMapped(off_ptr) &&
                                              static_cast<uint64_t>(off_ptr) + 4 <=
                                                  memory_.regionEnd(off_ptr)
                                          ? memory_.read<uint32_t>(off_ptr)
                                          : UINT32_MAX;
            if (bitfield && guest_at != UINT32_MAX && guest_at == bits_at) {
                added.push_back({off_ptr, iname, object, itype, bits_host, guest_at, align_bytes});
                continue;
            }
            bits_at = bitfield ? guest_at : UINT32_MAX;
            bits_host = iname;
            // The storage the run of bitfields from here shares: as wide as
            // the widest of them.
            if (bitfield && guest_at != UINT32_MAX) {
                for (uint32_t j = i + 1; j < count; ++j) {
                    const uint32_t jv = ivars + 8 + j * entsize;
                    if (jv < ivars || jv + kIvarSize > list_end) break;
                    const uint32_t jp = memory_.read<uint32_t>(jv);
                    const std::string jt = guestString(memory_.read<uint32_t>(jv + 8));
                    if (jt.empty() || jt[0] != 'b' || !jp || !memory_.isMapped(jp) ||
                        static_cast<uint64_t>(jp) + 4 > memory_.regionEnd(jp) ||
                        memory_.read<uint32_t>(jp) != guest_at)
                        break;
                    isize = std::max(isize, memory_.read<uint32_t>(jv + 16));
                }
            }
            if (!fresh) {
                added.push_back({off_ptr, iname, object, itype, iname, guest_at, align_bytes});
                continue;
            }
            // Encode as an opaque blob of the guest's size: the native runtime
            // only needs to reserve the right number of bytes, and the guest's
            // own code interprets them.
            //
            // The guest's own encoding is deliberately not passed on, however
            // exact it is. An ivar declared `@"UIView"` goes into the class's
            // ivar layout as a strong reference, and what the guest actually
            // stores there is a handle -- four bytes standing for an object
            // this side holds, and nothing the runtime can follow. From then on
            // every sweep the runtime makes over an instance's object ivars
            // dereferences it, somewhere with no way back to here.
            std::string enc = "[" + std::to_string(isize) + "c]";
            if (class_addIvar(cls, iname.c_str(), isize, align, enc.c_str())) {
                added.push_back({off_ptr, iname, object, itype, iname, guest_at, align_bytes});
            }
        }
    }

    // Methods must be attached before registration so the runtime sees a
    // complete class, but ivar offsets are only final afterwards.
    uint32_t methods = memory_.read<uint32_t>(ro + kRoMethods);
    addGuestMethods((void*)cls, methods, false);
    uint32_t meta = memory_.read<uint32_t>(guest_class);
    if (meta && memory_.isMapped(meta) && !isHandle(meta) &&
        meta + kClassData + 4 <= memory_.regionEnd(meta)) {
        uint32_t mro = memory_.read<uint32_t>(meta + kClassData) & ~3u;
        if (memory_.isMapped(mro) && mro + kRoMethods + 4 <= memory_.regionEnd(mro)) {
            addGuestMethods((void*)cls, memory_.read<uint32_t>(mro + kRoMethods), true);
        }
    }
    // A replay recorder's share buttons, which lead nowhere a phone still
    // has; see ios32RewireReplayShareScreen. UIKit's, so the phone's only.
#if TARGET_OS_IPHONE
    ios32RewireReplayShareScreen(cls, name);
#endif

    // And the guest's declared properties, which nothing else here carries
    // across. Methods and ivars were enough for every app until a model layer
    // asked the runtime what a class holds: Realm builds its schema out of
    // class_copyPropertyList, and a host stand-in with no properties on it
    // answers nothing, so the schema ends on a primary key property that "does
    // not exist" on its object.
    //
    // The attribute string is copied out verbatim rather than translated. A
    // property's type letter is the guest's own -- its NSInteger is `i` where
    // this side's is `q` -- and the code that reads it back is the guest's
    // too, so agreeing with the guest is the whole requirement. This is the
    // opposite of the ivar case just above, where the runtime itself walks
    // what the encoding claims.
    addGuestProperties((void*)cls, ro);
    // What the guest's own protocol lists say, where the app can afford them.
    if (guestProtocolsWanted()) addGuestProtocols((void*)cls, ro);

    // Key-value coding's last resort, for the ivars the runtime cannot read
    // for itself -- see guestSetUndefinedKey. After the guest's own methods, so
    // that a class which answers for its undefined keys keeps doing so; and
    // only on the classes that declared such an ivar, so that everything else
    // means exactly what NSObject means. A guest class below one of these
    // inherits it, and the lookup walks the ivars the same way.
    //
    // And only where what the class would answer otherwise is NSObject's. A
    // class inherits its superclass's answer, and class_addMethod puts this
    // one in front of it: Titanium's TiProxy answers its undefined keys out of
    // its dynamic properties and with nil for the rest, and its AppModule
    // declares an object ivar of its own -- so AppModule was given this, which
    // found no ivar for a key the proxy would have answered and raised as
    // NSObject does, and a Titanium app's app.js stopped at its first line.
    //
    // And on the classes that declared a scalar key-value coding sets from a
    // number -- a float, a BOOL, an integer -- or a struct it sets from a
    // value, which the runtime cannot read either, for the same reason; see
    // guestKeyKind.
    if (std::any_of(added.begin(), added.end(), [](const AddedIvar& a) {
            return a.object || keyValueScalar(a.type) || keyValueStruct(a.type);
        })) {
        addUndefinedKeyFallback((void*)cls);
    }

    // A titled section keeps the height its title needs. See
    // guestSectionHeight: the class is asked for its titles and not for its
    // heights, which is the shape every table of the era has.
    for (auto& pair : {std::pair<const char*, IMP>{"Header", (IMP)guestHeaderHeight},
                       std::pair<const char*, IMP>{"Footer", (IMP)guestFooterHeight}}) {
        const std::string title =
            std::string("tableView:titleFor") + pair.first + "InSection:";
        const std::string height =
            std::string("tableView:heightFor") + pair.first + "InSection:";
        SEL t = sel_registerName(title.c_str());
        SEL h = sel_registerName(height.c_str());
        // Read off the guest's own method lists and not asked of the runtime:
        // a miss in class_getInstanceMethod sends the class
        // +resolveInstanceMethod:, that send is the class's +initialize, and
        // this runs at bind for every guest class, before the guest has run
        // at all. A CALayer subclass's +initialize asks +needsDisplayForKey:
        // of each property it declares, the guest's answer was refused for
        // want of a running guest, and Core Animation kept the NO: a progress
        // layer bound that way never redraws its progress.
        auto implements = [&](SEL sel) {
            for (Class c = cls; c; c = class_getSuperclass(c)) {
                // The class being built is not in the synthesised set yet --
                // it goes in at the end of this function -- and is the
                // guest's all the same.
                if (c != cls && !isSynthesisedClass((const void*)c))
                    return class_getInstanceMethod(c, sel) != nullptr;
                unsigned n = 0;
                Method* ms = class_copyMethodList(c, &n);
                bool found = false;
                for (unsigned i = 0; i < n && !found; ++i) found = method_getName(ms[i]) == sel;
                free(ms);
                if (found) return true;
            }
            return false;
        };
        bool put = implements(t) && !implements(h) &&
                   class_addMethod(cls, h, pair.second, "d@:@q");
        if (getenv("IOS32_NIBWATCH"))
            NSLog(@"ios32: nib: %s %s %s", class_getName(cls),
                  put ? "takes" : "does not take", height.c_str());
    }

    // ...and where a nib would be looked for, on the controllers that are
    // built from one. See guestNibBundle: nothing else in the process can
    // answer nil with the guest's own bundle, and UIKit asks before it looks.
    if (Class vc = objc_getClass("UIViewController")) {
        if (classDescendsFrom((const void*)cls, vc)) {
            // Not where a guest class above this one answers for itself:
            // class_addMethod only declines when *this* class has the method,
            // and an inherited override would be shadowed rather than kept.
            // An ad SDK's house-ad controller inherits its ad controller's.
            auto guest_owns = [&](SEL sel, IMP ours) {
                for (Class c = class_getSuperclass(cls); c;
                     c = class_getSuperclass(c)) {
                    if (!isSynthesisedClass((const void*)c)) return false;
                    Class up = class_getSuperclass(c);
                    IMP here = class_getMethodImplementation(c, sel);
                    // Ours, put there when that class was materialised, is not
                    // the guest answering for itself.
                    if (up && here != ours &&
                        here != class_getMethodImplementation(up, sel))
                        return true;
                }
                return false;
            };
            if (!guest_owns(sel_registerName("nibBundle"), (IMP)guestNibBundle))
                class_addMethod(cls, sel_registerName("nibBundle"),
                                (IMP)guestNibBundle, "@@:");
            if (!guest_owns(sel_registerName("setTitle:"), (IMP)guestSetTitle))
                class_addMethod(cls, sel_registerName("setTitle:"),
                                (IMP)guestSetTitle, "v@:@");
            bool put = !guest_owns(sel_registerName("loadView"), (IMP)guestLoadView) &&
                       class_addMethod(cls, sel_registerName("loadView"),
                                       (IMP)guestLoadView, "v@:");
            if (getenv("IOS32_NIBWATCH"))
                NSLog(@"ios32: nib: %s under %s %s -loadView", class_getName(cls),
                      class_getName(class_getSuperclass(cls)),
                      put ? "takes" : "keeps its own");
        }
    }

    // ...and whether a view the guest left on its own window is one that can be
    // pressed at all. See guestEmptyPointInside.
    if (Class vw = objc_getClass("UIView")) {
        if (classDescendsFrom((const void*)cls, vw)) {
            // Not over a guest class above this one that answers for itself,
            // and not over its own: class_addMethod declines the second, and
            // this declines the first.
            bool owned = false;
            for (Class c = class_getSuperclass(cls); c && !owned;
                 c = class_getSuperclass(c)) {
                if (!isSynthesisedClass((const void*)c)) break;
                Class up = class_getSuperclass(c);
                IMP here = class_getMethodImplementation(
                    c, @selector(pointInside:withEvent:));
                owned = up && here != (IMP)guestEmptyPointInside &&
                        here != class_getMethodImplementation(
                                    up, @selector(pointInside:withEvent:));
            }
            Method m = class_getInstanceMethod(
                vw, @selector(pointInside:withEvent:));
            if (!owned && m) {
                class_addMethod(cls, @selector(pointInside:withEvent:),
                                (IMP)guestEmptyPointInside,
                                method_getTypeEncoding(m));
            }
        }
    }

    if (fresh) {
        // Instances must come out of the guest window, not the native heap, and
        // must not go back to the native heap either. class_addMethod does
        // nothing if the guest defines its own dealloc -- that case is handled
        // on the super-send path instead.
        //
        // Nor over a guest class above this one that allocates for itself.
        // class_addMethod declines only where this class has the method, and
        // a subclass that defines none inherits one: added here, ours shadows
        // the superclass's. A singleton base class that records each subclass's
        // shared instance in its +allocWithZone: then never records one,
        // because a subclass's +alloc no longer reaches it. +sharedInstance
        // finds none and makes another, which asks for the shared instance
        // itself, and so on, until the stack runs out before the app has
        // launched. The guest's override still reaches guestAllocWithZone
        // through [super allocWithZone:]; see the super-send case in msgSend.
        // Read off the method lists, as the titled-section check is, so no
        // class is asked and no +initialize runs.
        bool inherits_one = false;
        const SEL awz = sel_registerName("allocWithZone:");
        for (Class c = class_getSuperclass(cls);
             c && !inherits_one && isSynthesisedClass((const void*)c);
             c = class_getSuperclass(c)) {
            unsigned n = 0;
            Method* list = class_copyMethodList(object_getClass(c), &n);
            for (unsigned i = 0; i < n; ++i) {
                if (method_getName(list[i]) == awz &&
                    method_getImplementation(list[i]) != (IMP)guestAllocWithZone) {
                    inherits_one = true;
                    break;
                }
            }
            free(list);
        }
        if (!inherits_one) {
            class_addMethod(object_getClass(cls), awz, (IMP)guestAllocWithZone,
                            "@@:^{_NSZone=}");
        }
        class_addMethod(cls, sel_registerName("dealloc"), (IMP)guestDealloc, "v@:");
        // IOS32_RRTRACE=<substring of a class name>: every retain and release
        // the class's instances take from anywhere in the process, with the
        // count after it and the host frames that asked. IOS32_RCWATCH sees
        // only the guest's own sends; a count that never comes down after the
        // guest's last release is somebody else's, and this says whose.
        static const char* const rrtrace = getenv("IOS32_RRTRACE");
        if (__builtin_expect(rrtrace != nullptr, 0) && strstr(class_getName(cls), rrtrace))
            traceRetainsOf(cls);
        // IOS32_HOLDERS=<substring>: who has the instances that stay. Begun at
        // the first such class.
        static const char* const holders = getenv("IOS32_HOLDERS");
        if (__builtin_expect(holders != nullptr, 0) && strstr(class_getName(cls), holders) &&
            holders_watched_ != serial()) {
            holders_watched_ = serial();
            const uint64_t session = serial();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                               if (g_bridge && g_bridge->serial() == session)
                                   g_bridge->watchHolders(holders);
                           });
        }

        objc_registerClassPair(cls);
        // Straight into the cache isRegisteredClass keeps, because this is the
        // one way classes appear here that has nothing to do with an image
        // being loaded -- and the only one where what appeared is known.
        noteClassRegistered((const void*)cls);
        realm.classes.emplace(guest_class, (void*)cls);
    }
    guest_classes_.emplace(guest_class, (void*)cls);
    synthesised_classes_.insert((const void*)cls);
    synthesised_guest_.emplace((const void*)cls, guest_class);
    if (swift_class) swift_classes_.emplace((const void*)cls, guest_class);
    // The metaclass under its own guest address as well: a class method's super
    // send names that one rather than the class, and it is an address in the
    // image like any other -- indistinguishable, without this, from a pointer
    // to something that is not a class at all.
    if (meta && memory_.isMapped(meta) && !isHandle(meta)) {
        guest_classes_.emplace(meta, (void*)object_getClass(cls));
    }
    uint32_t class_handle = handleFor((void*)cls);
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        handles_.emplace((void*)cls, class_handle);
    }

    // An instance laid out the guest's way keeps its ivars where the guest's
    // offsets say (see guestLayoutIsFixed), and this side remembers them for
    // its own reads of that block -- the guest's offsets as its own runtime
    // would have left them, which is not always as the image holds them. A
    // class compiled without its superclass's @implementation in view was laid
    // out after the superclass's public ivars only, and the runtime slides its
    // ivars past the rest when it realises the class (moveIvars: by the
    // difference, rounded up to the largest alignment among them).
    // KSCrashInstallation keeps its crash buffer at +8, which its own file
    // reads as a constant; a subclass from another file has its first ivar at
    // +8 as well until slid, and -install finds a string where the buffer was.
    // The globals are written with the slid numbers, which is what the guest's
    // runtime wrote into them.
    //
    // A Swift class's instance is the guest's block too, and its ivars are
    // where the image put them unless they have to make room. They do below an
    // Objective-C class of the guest's with ivars its header does not show:
    // Swift knows the header alone, puts its first property right after the
    // object's own words, and reads it through a global the runtime slides.
    // Left as they were, a Realm model's strings lay over the schema its base
    // class keeps, and the first object added to the database was sent the
    // length of an address. Not a class Swift counts the instances of: all
    // that is above it is Swift's too, or the two words of a count that
    // libswiftCore's collections declare for the runtime, and its code has the
    // offsets as constants.
    const bool fixed_layout = !swift_class && guestLayoutIsFixed((const void*)cls);
    uint32_t slide = 0;
    if (fixed_layout || swift_class) {
        static Class const root = [NSObject class];
        Class up = class_getSuperclass(cls);
        const uint32_t super_size = swift_class ? ivarsAboveSwiftClass((const void*)cls)
                                    : up == root ? 4u
                                                 : guestDeclaredSize((const void*)up);
        const uint32_t start = memory_.read<uint32_t>(ro + kRoInstanceStart);
        if (start < super_size) {
            uint32_t widest = 1;
            for (const AddedIvar& a : added)
                if (a.off_ptr) widest = std::max(widest, a.align_bytes);
            slide = (super_size - start + widest - 1) & ~(widest - 1);
        }
        if (slide) fixed_slide_[(const void*)cls] = slide;
        else fixed_slide_.erase((const void*)cls);
    }
    for (const AddedIvar& a : added) {
        Ivar iv = class_getInstanceVariable(cls, a.host_name.c_str());
        if (!iv) continue;
        if ((fixed_layout || swift_class) && a.guest_at != UINT32_MAX)
            fixed_ivar_at_[(const void*)iv] = a.guest_at + slide;
        // Which of them hold a handle. Recorded against the Ivar rather than
        // the name because that is what the KVC fallback will have, and ahead
        // of the offset test because an outlet is reached by name and does not
        // need the guest's offset global to exist.
        if (a.object) object_ivars_.insert((const void*)iv);
        // And what the guest declared it as, which the class itself cannot
        // say: it was registered as an opaque blob (see the encoding above),
        // and that is what the runtime would answer. A guest that reads its
        // own class's ivars to find its properties reads the type to choose
        // between them -- one that takes only the `@` ones finds none in "[4c]"
        // and starts with every parameter nil.
        if (!a.type.empty()) ivar_guest_types_[(const void*)iv] = a.type;
        // Writable, whole, and only then written. An ivar offset global lives
        // in __DATA; anything else came out of metadata this side read as a
        // class_ro_t and that was not one. In a Swift app every entry in
        // __objc_classlist is a swift_class_t whose fields past the ObjC prefix
        // mean something else entirely -- one of them can point at
        // __TEXT,__const, which is mapped and read-only, and the write below is
        // then a bus error before a single guest instruction runs. Bridge code
        // runs with the guest's fault handler disarmed, so it takes the host
        // with it rather than failing as a guest fault.
        if (!a.off_ptr || !memory_.isWritable(a.off_ptr) ||
            static_cast<uint64_t>(a.off_ptr) + 4 > memory_.regionEnd(a.off_ptr)) {
            continue;
        }
        // Never this side's own offsets for a Swift class: its instances are
        // not laid out by them, and where Swift made the class at run time the
        // pointer names a word of the class's own metadata.
        if (fixed_layout || swift_class) {
            if (slide && a.guest_at != UINT32_MAX) {
                memory_.write<uint32_t>(a.off_ptr, a.guest_at + slide);
                ++ivars_relocated_;
            }
            continue;
        }
        memory_.write<uint32_t>(a.off_ptr, static_cast<uint32_t>(ivar_getOffset(iv)));
        ++ivars_relocated_;
    }
    return (void*)cls;
}


// ---- native -> guest ----------------------------------------------------
