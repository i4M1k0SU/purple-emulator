// Part of core/host/m32run.cpp: main's probe --relaunchprefix.
        if (do_relaunchprefix) {
            hdr("an app's class prefix, and whose controller is whose, launched twice");
            // What an app's classes are registered under, and what the bridge
            // takes for one of the app's classes by it: the question
            // guestOwnsController asks of every controller in a tree it is
            // shown, which decides whether a presentation is the guest's.
            //
            // A second launch of an app in one process is handed the classes
            // the first launch made, and names none. The prefix was filled on
            // the first asking, which on a first launch is the naming of the
            // first class; on the second nothing had asked by the time a
            // controller was presented, guestOwnsController read the member
            // itself, and an empty prefix matched every name -- UIKit's image
            // picker, which a guest had asked for, was taken for the guest's
            // own screen.
            //
            // So: two bridges in turn, each set to one bundle path, as two
            // launches of one app are; the first makes a class and the second
            // is handed it. Each is asked about a framework controller's name
            // and the class's own name after its class is made or kept, as a
            // presentation would ask -- and only then for the prefix itself,
            // since asking for it was what filled it.
            //
            // The class_t is at the top of the libraries' range, where an
            // address names the same class on every launch (see
            // pastEveryImage): a class made at run time is never kept.
            constexpr uint32_t kPage = 0x1F000000u, kSpan = 0x2000u;
            {
                std::string perr;
                if (!memory.mapRange(kPage, kSpan, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(kPage), 0, kSpan);
            }
            // The staged directory, whose own name is what the prefix is made
            // of. One that is there: the bridge opens the guest's NSBundle at
            // it, and where there is nothing to open, guestBundle and
            // guestLproj ask each other until the stack is gone.
            const char* tmp_env = getenv("TMPDIR");
            std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (root.back() != '/') root += '/';
            root += "ios32-relaunchprefix-XXXXXX";
            if (!mkdtemp(root.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
                return 1;
            }
            const std::string bundle = root + "/com.example.relaunch-prefix";
            mkdir(bundle.c_str(), 0755);
            static const char kFramework[] = "UIImagePickerController";
            const uint32_t class_at = kPage + 0x100, ro = kPage + 0x140,
                           name_at = kPage + 0x180;
            memcpy(memory.host(name_at), "Ios32RelaunchPrefixController",
                   sizeof "Ios32RelaunchPrefixController");
            // class_t: isa, superclass, cache, vtable, data. class_ro_t: flags,
            // instanceStart, instanceSize, ivarLayout, name, and nothing else.
            memory.write<uint32_t>(class_at + 16, ro);
            memory.write<uint32_t>(ro + 4, 4);
            memory.write<uint32_t>(ro + 8, 4);
            memory.write<uint32_t>(ro + 16, name_at);
            auto say = [](const char* what, const std::string& answer) {
                printf("  %-34s  %s\n", what, answer.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };

            // Each bridge gone before the next is made, as a session's is.
            void* made = nullptr;
            {
                ObjCBridge first(memory, loader);
                first.setGuestBundlePath(bundle);
                // The superclass as the class binding leaves it: a handle of
                // this bridge's for the framework class.
                memory.write<uint32_t>(class_at + 4,
                                       first.handleFor((void*)objc_getClass("NSObject")));
                made = first.materialiseForProbe(class_at, img);
                const char* name = made ? class_getName((Class)made) : "";
                say("first: the class is made", yes(made != nullptr));
                say("first: registered as", name);
                say("first: a framework's is the app's", yes(first.isThisAppsClassName(kFramework)));
                say("first: the guest's is the app's", yes(first.isThisAppsClassName(name)));
                say("first: the prefix", first.classPrefix());
            }
            {
                ObjCBridge second(memory, loader);
                second.setGuestBundlePath(bundle);
                void* kept = second.materialiseForProbe(class_at, img);
                const char* name = kept ? class_getName((Class)kept) : "";
                say("second: the class is kept", yes(kept && kept == made));
                say("second: registered as", name);
                say("second: a framework's is the app's",
                    yes(second.isThisAppsClassName(kFramework)));
                say("second: the guest's is the app's", yes(second.isThisAppsClassName(name)));
                say("second: the prefix", second.classPrefix());
            }
            rmdir(bundle.c_str());
            rmdir(root.c_str());
            return 0;
        }
