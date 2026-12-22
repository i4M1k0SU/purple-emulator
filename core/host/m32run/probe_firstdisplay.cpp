// Part of core/host/m32run.cpp: main's probe --firstdisplay.
        if (do_firstdisplay) {
            hdr("the first picture of a layer tree");
            // On a device the pass of the run loop a launch is in ends with
            // the transaction committed: every layer that needs a picture is
            // displayed, which is where a view's first -drawRect: comes from,
            // before any timer the launch scheduled can fire. The host makes
            // the launch from somewhere else in its run loop, so it does the
            // displaying itself once the launch has settled. See
            // ObjCBridge::displayGuestWindows.
            //
            // There are no windows here, and none are needed for the half
            // that can go wrong: which layers of a tree are displayed, in what
            // order, and what a display that changes the tree does to the
            // walk. So the tree is plain CALayers and the -drawRect: is a
            // delegate's -drawLayer:inContext:, which is the message UIKit
            // answers with a view's -drawRect:; it writes the layer's name
            // down. Each layer has a size, because a layer with none is given
            // no context and asked for nothing, as a view with none is not.
            dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
            Class layer_class = objc_getClass("CALayer");
            if (!layer_class) {
                printf("  no CALayer to ask\n");
                return 1;
            }
            using New = void* (*)(void*, SEL);
            using Do = void (*)(void*, SEL);
            using Give = void (*)(void*, SEL, void*);
            using SetFlag = void (*)(void*, SEL, signed char);
            using Flag = signed char (*)(void*, SEL);
            using StrOf = void* (*)(void*, SEL, const char*);
            using CStr = const char* (*)(void*, SEL);
            static std::string drawn;
            drawn.clear();
            static void* late_layer = nullptr;
            late_layer = nullptr;
            auto named = [&](const char* name) {
                void* l = reinterpret_cast<New>(objc_msgSend)((void*)layer_class,
                                                              sel_registerName("new"));
                void* s = reinterpret_cast<StrOf>(objc_msgSend)(
                    (void*)objc_getClass("NSString"),
                    sel_registerName("stringWithUTF8String:"), name);
                reinterpret_cast<Give>(objc_msgSend)(l, sel_registerName("setName:"), s);
                return l;
            };
            auto owes = [&](void* l) {
                reinterpret_cast<Do>(objc_msgSend)(l, sel_registerName("setNeedsDisplay"));
            };
            auto under = [&](void* parent, void* l) {
                reinterpret_cast<Give>(objc_msgSend)(parent, sel_registerName("addSublayer:"), l);
            };
            // The delegate, made once a process: a class cannot be made twice.
            static Class delegate_class = nullptr;
            if (!delegate_class) {
                delegate_class = objc_allocateClassPair((Class)objc_getClass("NSObject"),
                                                        "Ios32FirstDisplayProbe", 0);
                class_addMethod(
                    delegate_class, sel_registerName("drawLayer:inContext:"),
                    reinterpret_cast<IMP>(+[](void*, SEL, void* layer, void*) {
                        void* name = reinterpret_cast<New>(objc_msgSend)(layer,
                                                                         sel_registerName("name"));
                        const char* s = name ? reinterpret_cast<CStr>(objc_msgSend)(
                                                   name, sel_registerName("UTF8String"))
                                             : "?";
                        if (!drawn.empty()) drawn += ' ';
                        drawn += s;
                        // A picture that changes the tree it is in, as a
                        // -drawRect: of the guest's may: a layer hung under
                        // this one while it draws.
                        if (strcmp(s, "grows") == 0 && late_layer)
                            reinterpret_cast<Give>(objc_msgSend)(
                                layer, sel_registerName("addSublayer:"), late_layer);
                    }),
                    "v@:@^{CGContext=}");
                objc_registerClassPair(delegate_class);
            }
            void* delegate = reinterpret_cast<New>(objc_msgSend)((void*)delegate_class,
                                                                 sel_registerName("new"));
            struct Rect { double x, y, w, h; };
            using SetRect = void (*)(void*, SEL, Rect);
            auto made = [&](const char* name, bool needs) {
                void* l = named(name);
                reinterpret_cast<SetRect>(objc_msgSend)(l, sel_registerName("setBounds:"),
                                                        Rect{0, 0, 8, 8});
                reinterpret_cast<Give>(objc_msgSend)(l, sel_registerName("setDelegate:"),
                                                     delegate);
                if (needs) owes(l);
                return l;
            };
            // window
            //   first          owes a picture
            //     inner        owes a picture
            //   hidden         owes a picture, and is hidden
            //     under        owes a picture
            //   plain          owes nothing
            //     deep         owes a picture
            //   grows          owes a picture, and gains `late` while it draws
            void* window = made("window", true);
            void* first = made("first", true);
            void* inner = made("inner", true);
            void* hidden = made("hidden", true);
            void* below = made("under", true);
            void* plain = made("plain", false);
            void* deep = made("deep", true);
            void* grows = made("grows", true);
            late_layer = made("late", true);
            under(window, first);
            under(first, inner);
            under(window, hidden);
            under(hidden, below);
            under(window, plain);
            under(plain, deep);
            under(window, grows);
            reinterpret_cast<SetFlag>(objc_msgSend)(hidden, sel_registerName("setHidden:"), 1);
            auto say = [](const char* label, const std::string& v) {
                printf("  %-28s  %s\n", label, v.c_str());
            };
            auto flag = [&](void* l) {
                return reinterpret_cast<Flag>(objc_msgSend)(l, sel_registerName("needsDisplay"))
                           ? std::string("1")
                           : std::string("0");
            };
            say("nothing to walk", std::to_string(displayLayersOwed(nullptr)));
            const int n = displayLayersOwed(window);
            say("displayed", std::to_string(n));
            say("in the order", drawn);
            say("the hidden one still owes", flag(hidden) + " " + flag(below));
            say("the drawn ones still owe", flag(window) + " " + flag(inner) + " " + flag(deep));
            // The commit that follows finds nothing left to draw.
            drawn.clear();
            say("displayed the second time", std::to_string(displayLayersOwed(window)));
            say("drawn the second time", drawn.empty() ? "nothing" : drawn);
            // Shown, the hidden one is the next walk's.
            reinterpret_cast<SetFlag>(objc_msgSend)(hidden, sel_registerName("setHidden:"), 0);
            say("displayed once shown", std::to_string(displayLayersOwed(window)));
            say("drawn once shown", drawn);
            late_layer = nullptr;
            return 0;
        }
