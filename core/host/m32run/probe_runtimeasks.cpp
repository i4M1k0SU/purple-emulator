// Part of core/host/m32run.cpp: main's probe --runtimeasks.
        if (do_runtimeasks) {
            hdr("what the runtime is asked: is it a class, and what does a protocol say of it");
            // Both questions used to be answered by reading everything the
            // process has: every class for an address nothing had seen, and
            // every protocol on the main thread as the first of a guest's
            // methods was registered. On an iPad that was a second and two
            // thirds of one, of a launch. See isRegisteredClass and
            // protocolEncodings.
            auto num = [&](const char* what, long long v) { printf("  %-74s %lld\n", what, v); };
            auto is = [](const void* p) { return ObjCBridge::isRegisteredClassAddress(p); };
            auto lists = [] { return static_cast<long long>(ObjCBridge::classListRebuilds()); };

            // The first of all, an instance of a root class nothing has been
            // told of, and that class: a bare object is what a guest locks on.
            {
                const long long unread = lists();
                void* first = (void*)class_createInstance(objc_getClass("NSObject"), 0);
                num("the first question, of a bare object: not a class, and its class is one (1)",
                    !is(first) && is((const void*)objc_getClass("NSObject")) &&
                        is((const void*)objc_getClass("NSProxy")));
                num("...without the list (0)", lists() - unread);
            }

            // Classes of an image, some asked for themselves first and some by
            // their metaclass, which is how a message to a class arrives.
            unsigned n = 0;
            const char** names = objc_copyClassNamesForImage(
                class_getImageName(objc_getClass("NSBundle")), &n);
            long long before = lists(), yes = 0, asked = 0;
            for (unsigned i = 0; i < n && asked < 400; ++i) {
                Class one = objc_getClass(names[i]);
                if (!one) continue;
                const void* it = (const void*)one;
                const void* meta = (const void*)object_getClass((id)one);
                yes += is(++asked % 2 ? it : meta);
                yes += is(asked % 2 ? meta : it);
            }
            free(names);
            num("Foundation's classes and their metaclasses are classes (800)", yes);
            num("...and the runtime's list was read for them (0)", lists() - before);

            // What is not one.
            before = lists();
            void* bare = (void*)class_createInstance(objc_getClass("NSObject"), 0);
            void* text = (void*)CFStringCreateMutable(nullptr, 0);
            const void* const words[] = {objc_getClass("NSBundle"), nullptr, nullptr, nullptr};
            const void* self_named[4] = {self_named, self_named, nullptr, nullptr};
            num("a bare NSObject, a string, a word naming a class, a list of itself, no address (0)",
                is(bare) + is(text) + is(words) + is(self_named) + is((const void*)uintptr_t{0x7051000}));
            num("...and the list was read for the one of a class's shape alone (1)", lists() - before);
            const void* const root = (const void*)object_getClass((id)object_getClass((id)objc_getClass("NSBundle")));
            const void* const headed[] = {root, nullptr, nullptr, nullptr, nullptr, nullptr};
            const void* const at_headed[] = {headed, nullptr, nullptr, nullptr, nullptr, nullptr};
            num("nor a list headed by the root metaclass, nor what points at one (0)",
                is(headed) + is(at_headed));

            // A class made as the process runs, and one an image brings later.
            Class made = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32ProbeMadeNow", 0);
            objc_registerClassPair(made);
            num("a class made now is one, and its metaclass (2)",
                is((const void*)made) + is((const void*)object_getClass((id)made)));
            before = lists();
            const bool absent = objc_getClass("GKAgent2D") == nil;
            dlopen("/System/Library/Frameworks/GameplayKit.framework/GameplayKit", RTLD_LAZY);
            num("a class of a framework that has just come is one (1)",
                absent && is((const void*)objc_getClass("GKAgent2D")));
            num("...without the list (0)", lists() - before);

            // All of them, against the list itself.
            Class* all = objc_copyClassList(&n);
            long long missed = 0;
            before = lists();
            for (unsigned i = 0; i < n; ++i)
                missed += !is((const void*)all[i]) + !is((const void*)object_getClass((id)all[i]));
            free(all);
            num("classes of the runtime's list that are said not to be (0)", missed);
            printf("  of %u classes; the list was read %lld times\n", n, lists() - before);

            // The protocols, read ahead of the first question.
            ObjCBridge::readProtocolsAhead();
            for (int i = 0; i < 1000 && !ObjCBridge::protocolsRead(); ++i) usleep(10000);
            const size_t ahead = ObjCBridge::protocolsRead();
            objc_copyProtocolList(&n);
            num("the frameworks' protocols are read ahead (1)", ahead > 1000 && ahead <= n);
            auto declare = [](const char* name, const char* method, const char* types) {
                Protocol* p = objc_allocateProtocol(name);
                protocol_addMethodDescription(p, sel_registerName(method), types, false, true);
                objc_registerProtocol(p);
            };
            auto says = [](const char* method, const char* types) {
                const char* it = ObjCBridge::encodingTheProtocolsGive(method);
                return types ? it && !strcmp(it, types) : !it;
            };
            declare("Ios32ProbeArrivedLater", "ios32ProbeAgreed:", "v24@0:8@16");
            declare("Ios32ProbeSaysOneThing", "ios32ProbeDisputed:", "v24@0:8@16");
            declare("Ios32ProbeSaysAnother", "ios32ProbeDisputed:", "v20@0:8f16");
            num("one that came after is read by the first question (1)", says("ios32ProbeAgreed:", "v24@0:8@16"));
            num("a method two protocols describe differently has no answer (1)", says("ios32ProbeDisputed:", nullptr));
            num("a framework's delegate method has its own (1)",
                says("numberOfSectionsInTableView:", nullptr) || says("parserDidStartDocument:", "v24@0:8@16"));
            declare("Ios32ProbeCameTooLate", "ios32ProbeLate:", "v24@0:8@16");
            num("from then on the answers stand (1)", says("ios32ProbeLate:", nullptr));
            return 0;
        }
