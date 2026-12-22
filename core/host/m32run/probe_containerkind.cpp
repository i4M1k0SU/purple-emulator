// Part of core/host/m32run.cpp: main's probe --containerkind.
        if (do_containerkind) {
            hdr("a container that is not one");
            // A guest view controller that overrides -navigationController
            // and -tabBarController to answer an object that is no
            // UINavigationController and no UITabBarController, asked three
            // ways: by the guest itself, by a framework, and by the guest's
            // own -valueForKey:. The guest is answered its own object both
            // ways it asks; a framework is answered what the class under the
            // guest's answers, which here is nil. See ContainerKindGuard.
            //
            // This host has no UIKit, so the classes the guard asks for by
            // name are made here before anything asks: a UIViewController
            // whose getters answer nil, as UIKit's do for a controller no
            // container holds, and a UINavigationController and a
            // UITabBarController under it. The bridge gives a guest
            // controller that never sent [super init] UIKit's initialiser
            // before its first -valueForKey:, so the class has one, which
            // answers the object.
            //
            // The interpreter runs the image's own lowered code and nothing
            // written here at run time, so each override is one import trap,
            // as a method is in --ownmain: objc_retain, which the trampoline
            // calls with the receiver and which answers it. A controller
            // that answers itself is the imitation -- a UIViewController,
            // and no container. The same override on a class that does
            // descend from UINavigationController answers one, and that
            // answer is a framework's to have.
            //
            // For the same reason the guest's own send cannot be run to its
            // answer here. What is read of it is where the send left the
            // guest: at its own method, with no trampoline on the way.
            //
            // A method of the same name that answers no object -- two
            // words, as a long long -- is nobody's container and is handed
            // on as the guest gave it. It is on a class that inherits no
            // declaration of the name: under a view controller the method
            // overrides the framework's and has the framework's types,
            // whatever the guest wrote for its own.
            //
            // IOS32_CONTAINER_KIND=0 is the arm that hands a framework the
            // imitation.
            const uint32_t self_trap = loader.trapForSymbol("_objc_retain");
            if (!self_trap || loader.importIndexForTrap(self_trap) == UINT32_MAX) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            using Getter = void* (*)(void*, SEL);
            using Init = void* (*)(void*, SEL, void*, void*);
            const Getter nothing = [](void*, SEL) -> void* { return nullptr; };
            const Init init = [](void* self, SEL, void*, void*) { return self; };
            auto host_class = [](const char* name, Class super) {
                if (Class had = objc_getClass(name)) return had;
                Class made = objc_allocateClassPair(super, name, 0);
                if (made) objc_registerClassPair(made);
                return made;
            };
            Class controller = host_class("UIViewController", objc_getClass("NSObject"));
            Class navigation = host_class("UINavigationController", controller);
            host_class("UITabBarController", controller);
            if (!controller || !navigation) {
                printf("  the host classes could not be made\n");
                return 1;
            }
            for (const char* getter : {"navigationController", "tabBarController"})
                class_addMethod(controller, sel_registerName(getter), (IMP)nothing, "@16@0:8");
            class_addMethod(controller, sel_registerName("initWithNibName:bundle:"), (IMP)init,
                            "@32@0:8@16@24");

            const uint32_t scratch = 0xC0B00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            Interpreter probe(img, memory, loader);
            // Through dispatch, as the guest's own calls arrive.
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            auto send = [&](uint32_t receiver, const char* sel, uint32_t arg = 0) {
                return call("_objc_msgSend", {receiver, bridge.guestSelector(sel), arg});
            };
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            // A class of the guest's whose two getters are the trap.
            auto make = [&](const char* name, Class super, const char* types = "@@:") {
                const uint32_t cls = call("_objc_allocateClassPair",
                                          {bridge.handleFor((void*)super),
                                           text(scratch + 0x100, name), 0});
                for (const char* getter : {"navigationController", "tabBarController"})
                    call("_class_addMethod", {cls, bridge.guestSelector(getter), self_trap,
                                              text(scratch + 0x180, types)});
                call("_objc_registerClassPair", {cls});
                return send(send(cls, "alloc"), "init");
            };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            const uint32_t screen = make("Ios32ImitationScreen", controller);
            const uint32_t real = make("Ios32OwnNavigation", navigation);
            const uint32_t words = make("Ios32TwoWords", objc_getClass("NSObject"), "q@:");
            void* screen_obj = bridge.objectFor(screen);
            void* real_obj = bridge.objectFor(real);
            void* words_obj = bridge.objectFor(words);
            if (!screen_obj || !real_obj || !words_obj) {
                printf("  the classes could not be made\n");
                return 1;
            }
            {
                const char* v = getenv("IOS32_CONTAINER_KIND");
                say("such an answer is checked", !(v && v[0] == '0') ? "yes" : "no");
            }
            // Where the guest's own send goes: its method, the receiver
            // still in r0.
            auto guest_sends = [&](uint32_t object) {
                const uint32_t still = send(object, "navigationController");
                return std::string(still == object && probe.cpu().pc() == (self_trap & ~1u)
                                       ? "at its own method"
                                       : "somewhere else");
            };
            auto host_says = [&](void* object, const char* getter) {
                void* answer =
                    reinterpret_cast<Getter>(objc_msgSend)(object, sel_registerName(getter));
                return std::string(!answer ? "nothing" : answer == object ? "itself" : "another");
            };
            say("sent by the guest, it is", guest_sends(screen));
            say("asked by a framework", host_says(screen_obj, "navigationController"));
            say("the tab bar's, by one", host_says(screen_obj, "tabBarController"));
            CFStringRef key = CFStringCreateWithCString(nullptr, "navigationController",
                                                        kCFStringEncodingUTF8);
            const uint32_t keyed = send(screen, "valueForKey:", bridge.handleFor((void*)key));
            say("asked by the guest's KVC",
                !keyed ? "nothing" : bridge.objectFor(keyed) == screen_obj ? "itself" : "another");
            say("...and sent again, it is", guest_sends(screen));
            // And a guest class that is a navigation controller, answering
            // itself: the answer is of the class, and is handed on.
            say("a real one, by a framework", host_says(real_obj, "navigationController"));
            // ...but not as a tab bar controller, which it is not.
            say("...as a tab bar's", host_says(real_obj, "tabBarController"));
            // And the method that answers two words: the receiver's handle
            // is the low one, as the trap left it.
            {
                const long long answer = reinterpret_cast<long long (*)(void*, SEL)>(objc_msgSend)(
                    words_obj, sel_registerName("navigationController"));
                say("two words by that name",
                    static_cast<uint32_t>(answer) == words ? "as the guest gave them"
                                                           : "something else");
            }
            return 0;
        }
