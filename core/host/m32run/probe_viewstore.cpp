// Part of core/host/m32run.cpp: main's probe --viewstore.
        if (do_viewstore) {
            hdr("a view's context, kept past its drawRect:");
            // On iPhone OS a view's backing store was one bitmap and its
            // context one context from display to display. A game could keep
            // the context its first -drawRect: was handed, draw every later
            // frame into it from a timer, and have -setNeedsDisplay show what
            // it had drawn. Here every display has a context of its own, and
            // the kept one draws nowhere. See CgBridge::keptContext.
            //
            // There is no UIKit here, and the half that can go wrong needs
            // none: which context is taken for a kept one, what the guest's
            // word for it names afterwards, and what the next display is
            // given. So the view is a layer -- it has bounds, which is what
            // is asked of a view -- and each display's context is a bitmap
            // made for it, flipped as UIKit's is, with the bridge told of the
            // -drawRect: at both ends as the trampoline tells it. The guest's
            // drawing is two of its own C calls, made as its imports reach
            // them.
            dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
            Class layer_class = objc_getClass("CALayer");
            if (!layer_class) {
                printf("  no CALayer to ask\n");
                return 1;
            }
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0300000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            auto args_in = [&](const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                const uint32_t sp = scratch + 0x7000;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
            };
            auto cf = [&](const char* sym, const std::vector<uint32_t>& args) -> bool {
                args_in(args);
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                return idx != UINT32_MAX && bridge.dispatch(probe, idx).handled;
            };
            auto fl = [](float f) {
                uint32_t u;
                memcpy(&u, &f, 4);
                return u;
            };
            using New = void* (*)(void*, SEL);
            struct Rect { double x, y, w, h; };
            using SetRect = void (*)(void*, SEL, Rect);
            using SetValue = void (*)(void*, SEL, void*, void*);
            using NumOf = void* (*)(void*, SEL, signed char);
            using StrOf = void* (*)(void*, SEL, const char*);
            auto view_of = [&](double w, double h) {
                void* l = reinterpret_cast<New>(objc_msgSend)((void*)layer_class,
                                                              sel_registerName("new"));
                reinterpret_cast<SetRect>(objc_msgSend)(l, sel_registerName("setBounds:"),
                                                        Rect{0, 0, w, h});
                return l;
            };
            auto resized = [&](void* l, double w, double h) {
                reinterpret_cast<SetRect>(objc_msgSend)(l, sel_registerName("setBounds:"),
                                                        Rect{0, 0, w, h});
            };
            auto clears = [&](void* l, bool on) {
                void* n = reinterpret_cast<NumOf>(objc_msgSend)(
                    (void*)objc_getClass("NSNumber"), sel_registerName("numberWithBool:"),
                    on ? 1 : 0);
                void* k = reinterpret_cast<StrOf>(objc_msgSend)(
                    (void*)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"),
                    "clearsContextBeforeDrawing");
                reinterpret_cast<SetValue>(objc_msgSend)(l, sel_registerName("setValue:forKey:"),
                                                         n, k);
            };
            // The context a display is given: a new one each time.
            auto display_context = [](size_t w, size_t h) {
                CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                CGContextRef c = CGBitmapContextCreate(
                    nullptr, w, h, 8, w * 4, space,
                    static_cast<uint32_t>(kCGImageAlphaPremultipliedFirst) |
                        kCGBitmapByteOrder32Little);
                CGColorSpaceRelease(space);
                CGContextClearRect(c, CGRectMake(0, 0, w, h));
                CGContextTranslateCTM(c, 0, h);
                CGContextScaleCTM(c, 1, -1);
                return c;
            };
            // A pixel of a bitmap, row 0 at the top: "bbggrraa".
            auto pixel = [](CGContextRef c, size_t x, size_t y) {
                const uint8_t* p = static_cast<const uint8_t*>(CGBitmapContextGetData(c)) +
                                   y * CGBitmapContextGetBytesPerRow(c) + x * 4;
                char s[16];
                snprintf(s, sizeof s, "%02x%02x%02x%02x", p[0], p[1], p[2], p[3]);
                return std::string(s);
            };
            auto say = [](const char* label, const std::string& v) {
                printf("  %-44s  %s\n", label, v.c_str());
            };
            auto yes = [&](const char* label, bool v) { say(label, v ? "yes" : "no"); };
            CgBridge& cg = bridge.cg();
            // A display of a view whose -drawRect: draws nothing itself.
            auto display = [&](void* view, CGContextRef c) {
                cg.noteDrawRect(view, c);
                cg.endDrawRect(view, c);
            };
            // White over the whole of whatever the word names: a stroke wider
            // than the view.
            auto guest_paints = [&](uint32_t word, float w, float h) {
                return cf("_CGContextSetGrayStrokeColor", {word, fl(1), fl(1)}) &&
                       cf("_CGContextStrokeRectWithWidth",
                          {word, fl(0), fl(0), fl(w), fl(h), fl(64)});
            };

            // A view that asks for its context and uses it only while its
            // -drawRect: runs. Displayed first, so that there is a returned
            // context to tell the next one from.
            void* plain = view_of(8, 6);
            CGContextRef plain_first = display_context(8, 6);
            cg.noteDrawRect(plain, plain_first);
            const uint32_t plain_word = bridge.handleFor(plain_first);
            cg.noteContextHanded(plain_first, plain_word);
            guest_paints(plain_word, 8, 6);
            cg.endDrawRect(plain, plain_first);

            // The first display: the guest asks for the context, and uses it
            // while its -drawRect: is still running.
            void* view = view_of(8, 6);
            CGContextRef first = display_context(8, 6);
            cg.noteDrawRect(view, first);
            const uint32_t word = bridge.handleFor(first);
            cg.noteContextHanded(first, word);
            yes("the guest's calls are answered", guest_paints(word, 8, 6));
            yes("inside its drawRect: the context is itself",
                bridge.objectFor(word) == first && cg.viewStores() == 0);
            cg.endDrawRect(view, first);
            say("the first display", pixel(first, 4, 3));
            // Between displays, from a timer: the kept word, used again.
            CGContextClearRect(first, CGRectMake(0, 0, 8, 6));
            guest_paints(word, 8, 6);
            CGContextRef store = static_cast<CGContextRef>(bridge.objectFor(word));
            say("views with a store", std::to_string(cg.viewStores()));
            yes("the kept word names the store", store && store != first);
            say("the store is the view's size in points",
                store && store != first
                    ? std::to_string(CGBitmapContextGetWidth(store)) + "x" +
                          std::to_string(CGBitmapContextGetHeight(store))
                    : "none");
            say("the context of the first display got", pixel(first, 4, 3));
            // The next display draws nothing of its own.
            CGContextRef second = display_context(8, 6);
            display(view, second);
            say("the second display", pixel(second, 4, 3));
            // The right way up: a red row along the top of the store, in the
            // coordinates a view's context has.
            if (store && store != first) {
                CGContextSetRGBFillColor(store, 1, 0, 0, 1);
                CGContextFillRect(store, CGRectMake(0, 0, 8, 1));
            }
            CGContextRef third = display_context(8, 6);
            display(view, third);
            say("the third display, top and bottom", pixel(third, 4, 0) + " " + pixel(third, 4, 5));
            // What was drawn stays from display to display...
            CGContextRef fourth = display_context(8, 6);
            display(view, fourth);
            say("the fourth display, nothing drawn since",
                pixel(fourth, 4, 0) + " " + pixel(fourth, 4, 5));
            // ...unless the view clears its context before drawing.
            clears(view, true);
            CGContextRef fifth = display_context(8, 6);
            display(view, fifth);
            say("a view that clears, displayed", pixel(fifth, 4, 0) + " " + pixel(fifth, 4, 5));
            clears(view, false);
            // The view grows: the word is still the guest's, the store is the
            // new size, and the old picture is in its top left.
            guest_paints(word, 8, 6);
            resized(view, 16, 6);
            CGContextRef sixth = display_context(16, 6);
            display(view, sixth);
            CGContextRef grown = static_cast<CGContextRef>(bridge.objectFor(word));
            say("the store after the view grew",
                grown && grown != first && CGBitmapContextGetData(grown)
                    ? std::to_string(CGBitmapContextGetWidth(grown)) + "x" +
                          std::to_string(CGBitmapContextGetHeight(grown))
                    : "none");
            say("the sixth display, old part and new", pixel(sixth, 2, 3) + " " + pixel(sixth, 13, 3));
            // And the view that kept nothing has none, and its word is the
            // context it always was.
            CGContextRef plain_second = display_context(8, 6);
            display(plain, plain_second);
            yes("the view that kept nothing has no store",
                bridge.objectFor(plain_word) == plain_first &&
                    cg.viewStores() == (store && store != first ? 1u : 0u));
            say("its second display", pixel(plain_second, 4, 3));
            return 0;
        }
