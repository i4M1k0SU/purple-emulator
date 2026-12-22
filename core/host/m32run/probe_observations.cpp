// Part of core/host/m32run.cpp: main's probe --observations.
        if (do_observations) {
            hdr("what is held of an observed object and of a camera's delegate");
            // Key-value observing keeps neither the observer nor the object
            // it observes, and AVCaptureVideoDataOutput names its
            // sample-buffer delegate weakly. Both are measured first, on this
            // Mac's own frameworks, with objects made here. Then the bridge's
            // half, with a class the guest's way and instances of it on the
            // guest's heap: the record it keeps of each observation, which
            // named the observed object with a retain of its own until the
            // observer went and was not taken out when the guest took the
            // observation off, and the camera's delegate, which it named as a
            // bare pointer. An instance the bridge recycles is told by a
            // guest __weak slot, which reads nil from then on.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0E60000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 256;
            uint32_t text_at = scratch + 0x400, slot_at = scratch + 0x2000;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto call = [&](const char* sym, const std::vector<uint32_t>& regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) return 0;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                for (size_t i = 0; i < regs.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = regs[i];
                    else memory.write<uint32_t>(stack_top + 4 * static_cast<uint32_t>(i - 4), regs[i]);
                }
                probe.cpu().lr() = 0;
                probe.cpu().pc() = 0;
                return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
            };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-64s %s\n", what, value.c_str());
            };
            using Send0 = void* (*)(void*, SEL);
            using Send2 = void* (*)(void*, SEL, void*, void*);
            using Send4 = void (*)(void*, SEL, void*, void*, unsigned long, void*);
            auto host0 = [](void* to, const char* sel) {
                return reinterpret_cast<Send0>(objc_msgSend)(to, sel_registerName(sel));
            };
            auto count = [](const void* o) {
                return o ? std::to_string(static_cast<long>(CFGetRetainCount((CFTypeRef)o))) : "-";
            };
            void* const key = (void*)CFSTR("value");
            // Whether a weak reference still names its object, read inside a
            // pool of its own: objc_loadWeak answers autoreleased.
            auto alive = [&](id* weak) {
                void* pool = host0(host0((void*)objc_getClass("NSAutoreleasePool"), "alloc"),
                                   "init");
                const bool there = objc_loadWeak(weak) != nil;
                host0(pool, "drain");
                return there;
            };

            // Foundation's own. An object made here, observed by another and
            // by itself; their counts before and after, and whether each is
            // freed by its one release, told by a weak reference.
            {
                auto made = [&] { return host0(host0((void*)objc_getClass("NSObject"), "alloc"), "init"); };
                auto freedBy = [&](void* o, const std::function<void()>& release) {
                    id weak = nil;
                    objc_storeWeak(&weak, (id)o);
                    release();
                    const bool gone = !alive(&weak);
                    objc_storeWeak(&weak, nil);
                    return gone;
                };
                void* observed = made();
                void* observer = made();
                const std::string before = count(observed) + " " + count(observer);
                reinterpret_cast<Send4>(objc_msgSend)(
                    observed, sel_registerName("addObserver:forKeyPath:options:context:"),
                    observer, key, 0, nullptr);
                say("Foundation: observed and observer, before and after",
                    before + " | " + count(observed) + " " + count(observer));
                reinterpret_cast<Send2>(objc_msgSend)(
                    observed, sel_registerName("removeObserver:forKeyPath:"), observer, key);
                const bool freed = freedBy(observed, [&] { host0(observed, "release"); });
                host0(observer, "release");
                say("Foundation: ...and the observed object goes with its release",
                    freed ? "freed" : "alive");
                void* itself = made();
                const std::string own = count(itself);
                reinterpret_cast<Send4>(objc_msgSend)(
                    itself, sel_registerName("addObserver:forKeyPath:options:context:"),
                    itself, key, 0, nullptr);
                const std::string observing = count(itself);
                reinterpret_cast<Send2>(objc_msgSend)(
                    itself, sel_registerName("removeObserver:forKeyPath:"), itself, key);
                say("Foundation: an object observing itself",
                    own + " " + observing + ", " +
                        (freedBy(itself, [&] { host0(itself, "release"); }) ? "freed" : "alive"));
            }
            // AVFoundation's: a delegate given to an output, its count, and
            // what the output names once the delegate's owner lets go.
            if (Class output_class = objc_getClass("AVCaptureVideoDataOutput")) {
                void* output = host0(host0((void*)output_class, "alloc"), "init");
                void* delegate = host0(host0((void*)objc_getClass("NSObject"), "alloc"), "init");
                dispatch_queue_t queue = dispatch_queue_create("ios32.observations", nullptr);
                const std::string before = count(delegate);
                reinterpret_cast<Send2>(objc_msgSend)(
                    output, sel_registerName("setSampleBufferDelegate:queue:"), delegate,
                    (void*)queue);
                const std::string given = count(delegate);
                id weak = nil;
                objc_storeWeak(&weak, (id)delegate);
                host0(delegate, "release");
                const bool gone = !alive(&weak);
                objc_storeWeak(&weak, nil);
                bool named = false;
                {
                    void* pool = host0(host0((void*)objc_getClass("NSAutoreleasePool"), "alloc"),
                                       "init");
                    named = host0(output, "sampleBufferDelegate") != nullptr;
                    host0(pool, "drain");
                }
                say("AVFoundation: a sample-buffer delegate, given and let go of",
                    before + " " + given + ", " + (gone ? "freed" : "alive") + ", names " +
                        (named ? "it" : "nil"));
                host0(output, "release");
                dispatch_release(queue);
            }

            // The bridge's. A class made the guest's way, and instances of it
            // the guest owns.
            const uint32_t cls = call("_objc_allocateClassPair",
                                      {bridge.handleFor((void*)objc_getClass("NSObject")),
                                       text("Ios32ObservationsProbe"), 0});
            call("_objc_registerClassPair", {cls});
            auto send = [&](uint32_t to, const char* sel, std::vector<uint32_t> rest = {}) {
                rest.insert(rest.begin(), {to, bridge.guestSelector(sel)});
                return call("_objc_msgSend", rest);
            };
            // An instance, with a guest __weak slot naming it.
            struct Made {
                uint32_t obj = 0, slot = 0;
            };
            auto make = [&] {
                Made m;
                m.obj = send(send(cls, "alloc"), "init");
                m.slot = slot_at;
                slot_at += 4;
                if (m.obj) call("_objc_initWeak", {m.slot, m.obj});
                return m;
            };
            auto gone = [&](const Made& m) {
                return memory.read<uint32_t>(m.slot) == 0 ? "freed" : "alive";
            };
            auto rc = [&](const Made& m) { return count(m.obj ? bridge.objectFor(m.obj) : nullptr); };
            auto records = [&] { return std::to_string(bridge.registrationsRecorded()); };
            const uint32_t path = bridge.handleFor(key);
            const uint32_t context = 0x1234;
            {
                Made observed = make(), observer = make();
                if (!observed.obj || !observer.obj) {
                    printf("  the class or its instances could not be made\n");
                    return 1;
                }
                const std::string before = rc(observed) + " " + rc(observer);
                send(observed.obj, "addObserver:forKeyPath:options:context:",
                     {observer.obj, path, 0, 0});
                say("the observed object and its observer, before and after",
                    before + " | " + rc(observed) + " " + rc(observer));
                say("...recorded", records());
                send(observed.obj, "removeObserver:forKeyPath:", {observer.obj, path});
                say("...and taken out with removeObserver:forKeyPath:", records());
                send(observed.obj, "addObserver:forKeyPath:options:context:",
                     {observer.obj, path, 0, context});
                send(observed.obj, "addObserver:forKeyPath:options:context:",
                     {observer.obj, path, 0, context});
                const std::string twice = records();
                send(observed.obj, "removeObserver:forKeyPath:context:",
                     {observer.obj, path, context});
                const std::string once = records();
                send(observed.obj, "removeObserver:forKeyPath:context:",
                     {observer.obj, path, context});
                say("...one at a time with removeObserver:forKeyPath:context:",
                    twice + " " + once + " " + records());
                // Let go of while observed: the guest never took it off.
                send(observed.obj, "addObserver:forKeyPath:options:context:",
                     {observer.obj, path, 0, 0});
                send(observed.obj, "release");
                say("an observed object goes with the guest's last release", gone(observed));
                send(observer.obj, "release");
                say("...and its observer after it, with the record",
                    std::string(gone(observer)) + ", " + records());
            }
            {
                Made itself = make();
                const std::string own = rc(itself);
                send(itself.obj, "addObserver:forKeyPath:options:context:",
                     {itself.obj, path, 0, 0});
                const std::string observing = rc(itself);
                send(itself.obj, "release");
                say("an object observing itself goes with the guest's last release",
                    own + " " + observing + ", " + gone(itself) + ", " + records());
            }
            {
                Made itself = make();
                send(itself.obj, "addObserver:forKeyPath:options:context:",
                     {itself.obj, path, 0, 0});
                send(itself.obj, "removeObserver:forKeyPath:", {itself.obj, path});
                send(itself.obj, "release");
                say("...and one that took the observation off first",
                    std::string(gone(itself)) + ", " + records());
            }
            // An object of a class that refuses weak references, observed by
            // a guest's object: the record cannot name it weakly, so it holds
            // it, as every record did before, and takes the observation off
            // when the observer goes. Counted with the handle table's own two.
            {
                Class refusing = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                        "Ios32ObservationsRefusingWeak", 0);
                class_addMethod(refusing, sel_registerName("allowsWeakReference"),
                                reinterpret_cast<IMP>(+[](id, SEL) -> BOOL { return NO; }), "c@:");
                objc_registerClassPair(refusing);
                void* observed = host0(host0((void*)refusing, "alloc"), "init");
                const uint32_t handle = bridge.handleFor(observed);
                Made observer = make();
                const std::string before = count(observed);
                send(handle, "addObserver:forKeyPath:options:context:", {observer.obj, path, 0, 0});
                const std::string during = count(observed) + ", " + records();
                send(observer.obj, "release");
                const bool still = host0(observed, "observationInfo") != nullptr;
                say("one that refuses weak references, held while observed",
                    before + " " + during + " | " + gone(observer) + ", " + count(observed) +
                        ", " + (still ? "still observed" : "observed by nobody") + ", " +
                        records());
            }
            // The camera's delegate, named as the setter's arm names it.
            {
                Made delegate = make();
                void* object = bridge.objectFor(delegate.obj);
                const std::string before = rc(delegate);
                bridge.nameCameraDelegate(object);
                const std::string named = rc(delegate);
                void* now = bridge.cameraDelegateRetained();
                const bool itself = now == object;
                if (now) host0(now, "release");
                send(delegate.obj, "release");
                void* after = bridge.cameraDelegateRetained();
                if (after) host0(after, "release");
                say("a camera's delegate, named and let go of by the guest",
                    before + " " + named + ", names " + (itself ? "it" : "another") + ", " +
                        gone(delegate) + ", names " + (after ? "something" : "nobody"));
                bridge.nameCameraDelegate(nullptr);
            }
        }
