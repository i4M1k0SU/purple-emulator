// Part of core/host/m32run.cpp: main's probe --nillist.
        if (do_nillist) {
            hdr("a list of objects that ends at nil");
            // A framework method that takes a list of objects ended by nil,
            // sent as a guest sends one: the declared arguments and then the
            // list, through r2, r3 and the stack, with words after the nil that
            // are no part of it. A class made here has the appearance form and
            // answers the names it was handed; CoreImage's own CIFilter takes
            // the other, and NSExpression a format with its list.
            struct Listed {
                static const void* names(void*, SEL, const void* first, ...) {
                    CFMutableStringRef got = CFStringCreateMutable(nullptr, 0);
                    va_list ap;
                    va_start(ap, first);
                    int n = 0;
                    for (const void* o = first; o && n < 64; o = va_arg(ap, const void*), ++n) {
                        if (n) CFStringAppend(got, CFSTR(" "));
                        CFStringAppend(got, static_cast<CFStringRef>(o));
                    }
                    va_end(ap);
                    return got;
                }
                static const void* one(void*, SEL, const void* first, ...) { return first; }
                static const void* written(void*, SEL, CFStringRef format, ...) {
                    va_list ap;
                    va_start(ap, format);
                    CFStringRef got = CFStringCreateWithFormatAndArguments(nullptr, nullptr, format, ap);
                    va_end(ap);
                    return got;
                }
                static const void* titles(void*, SEL, const void*, const void*, const void*, const void* cancel,
                                          const void* first, ...) {
                    CFMutableStringRef got = CFStringCreateMutableCopy(nullptr, 0, static_cast<CFStringRef>(cancel));
                    va_list ap;
                    va_start(ap, first);
                    int n = 0;
                    for (const void* o = first; o && n < 64; o = va_arg(ap, const void*), ++n)
                        CFStringAppendFormat(got, nullptr, CFSTR(" %@"), o);
                    va_end(ap);
                    return got;
                }
            };
            Class listed = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32NilListed", 0);
            objc_registerClassPair(listed);
            Class meta = object_getClass(reinterpret_cast<id>(listed));
            class_addMethod(meta, sel_registerName("appearanceWhenContainedIn:"), (IMP)Listed::names, "@@:@");
            class_addMethod(meta, sel_registerName("apply:"), (IMP)Listed::one, "@@:@");
            const char* const alert = "initWithTitle:message:delegate:cancelButtonTitle:otherButtonTitles:";
            class_addMethod(listed, sel_registerName(alert), (IMP)Listed::titles, "@@:@@@@@");
            class_addMethod(listed, sel_registerName("initWithObjects:"), (IMP)Listed::names, "@@:@");
            class_addMethod(listed, sel_registerName("initWithFormat:"), (IMP)Listed::written, "@@:@");
            dlopen("/System/Library/Frameworks/CoreImage.framework/CoreImage", RTLD_NOW);

            const uint32_t scratch = 0xC0B00000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            Interpreter probe(img, memory, loader);
            uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            uint32_t to_super = 0;
            auto send = [&](Class receiver, const char* sel, const std::vector<uint32_t>& args) -> void* {
                std::vector<uint32_t> words = {to_super ? to_super : bridge.handleFor((void*)receiver),
                                               bridge.guestSelector(sel)};
                words.insert(words.end(), args.begin(), args.end());
                words.resize(words.size() + 24, 0xDEAD0001u);
                for (size_t i = 0; i < words.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = words[i];
                    else memory.write<uint32_t>(scratch + 0x7000 + 4 * static_cast<uint32_t>(i - 4), words[i]);
                }
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: %s\n", sel, br.error.c_str());
                    return nullptr;
                }
                return bridge.objectFor(probe.cpu().r[0]);
            };
            auto word = [&](const void* o) { return bridge.handleFor(const_cast<void*>(o)); };
            auto text = [](const void* o) -> std::string {
                if (!o) return "nothing";
                CFStringRef said = CFStringCreateWithFormat(nullptr, nullptr, CFSTR("%@"), o);
                char out[256] = "";
                CFStringGetCString(said, out, sizeof out, kCFStringEncodingUTF8);
                CFRelease(said);
                return out;
            };
            auto say = [&](const char* what, const void* answer) { printf("  %s: %s\n", what, text(answer).c_str()); };
            say("three", send(listed, "appearanceWhenContainedIn:",
                              {word(CFSTR("a")), word(CFSTR("b")), word(CFSTR("c")), 0}));
            say("one", send(listed, "appearanceWhenContainedIn:", {word(CFSTR("a")), 0}));
            say("none", send(listed, "appearanceWhenContainedIn:", {0}));
            std::vector<uint32_t> many;
            for (int i = 0; i < 14; ++i)
                many.push_back(word(CFStringCreateWithFormat(nullptr, nullptr, CFSTR("n%d"), i)));
            many.push_back(0);
            say("fourteen", send(listed, "appearanceWhenContainedIn:", many));
            say("a method of that name that takes one", send(listed, "apply:", {word(CFSTR("a")), word(CFSTR("b"))}));
            const double half = 0.5, two = 2;
            void* filter = send(objc_getClass("CIFilter"), "filterWithName:keysAndValues:",
                                {word(CFSTR("CIColorControls")), word(CFSTR("inputContrast")),
                                 word(CFNumberCreate(nullptr, kCFNumberDoubleType, &two)), word(CFSTR("inputSaturation")),
                                 word(CFNumberCreate(nullptr, kCFNumberDoubleType, &half)), 0});
            auto value = [&](CFStringRef key) {
                using Ask = const void* (*)(void*, SEL, const void*);
                return text(filter ? reinterpret_cast<Ask>(objc_msgSend)(filter, sel_registerName("valueForKey:"), key)
                                   : nullptr);
            };
            printf("  a filter's contrast and saturation: %s %s\n", value(CFSTR("inputContrast")).c_str(),
                   value(CFSTR("inputSaturation")).c_str());
            say("an expression", send(objc_getClass("NSExpression"), "expressionWithFormat:",
                                      {word(CFSTR("%K + %d")), word(CFSTR("age")), 3}));
            // An initialiser of a class's and of its mutable twin's, each
            // sent to what +alloc answered: an object that is not to be written
            // to is its own copy, and the other's copy is another.
            auto kinds = [&](const char* cls, const char* twin, const char* sel, const std::vector<uint32_t>& args,
                             const char* of = "") {
                printf("  %s%s %s", of, cls, sel);
                for (const char* name : {cls, twin}) {
                    void* const allocated = send(objc_getClass(name), "alloc", {});
                    void* const made = send(static_cast<Class>(allocated), sel, args);
                    void* const copy = made ? reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                                                  made, sel_registerName("copy")) : nullptr;
                    std::string said = text(made);
                    for (char& c : said) c = c == '\n' ? ' ' : c;
                    said.erase(std::unique(said.begin(), said.end(), [](char a, char b) { return a == ' ' && b == ' '; }), said.end());
                    printf("%s %s, %s", name == cls ? ":" : ";", said.c_str(),
                           !made ? "none" : copy == made ? "its own copy" : "its copy is another");
                }
                printf("\n");
            };
            const uint32_t a = word(CFSTR("a")), b = word(CFSTR("b")), pair = scratch + 0x100, lent = scratch + 0x200;
            const uint32_t here = word(CFLocaleCreate(nullptr, CFSTR("en_US"))), line = word(CFSTR("%@ and %d more than that of them"));
            for (uint32_t i = 0; i < 2; ++i) {
                memory.write<uint32_t>(pair + 4 * i, i ? b : a);
                memory.write<uint32_t>(lent + 4 * i, i ? 7 : a);
            }
            kinds("NSString", "NSMutableString", "initWithFormat:", {line, a, 7});
            kinds("NSString", "NSMutableString", "initWithFormat:locale:", {line, here, a, 7});
            kinds("NSString", "NSMutableString", "initWithFormat:arguments:", {line, lent});
            kinds("NSArray", "NSMutableArray", "initWithObjects:", {a, b, 0});
            kinds("NSArray", "NSMutableArray", "initWithObjects:count:", {pair, 2});
            kinds("NSSet", "NSMutableSet", "initWithObjects:", {a, 0});
            kinds("NSSet", "NSMutableSet", "initWithObjects:count:", {pair, 1});
            kinds("NSOrderedSet", "NSMutableOrderedSet", "initWithObjects:", {a, b, 0});
            kinds("NSOrderedSet", "NSMutableOrderedSet", "initWithObjects:count:", {pair, 2});
            kinds("NSDictionary", "NSMutableDictionary", "initWithObjectsAndKeys:", {a, b, 0});
            kinds("NSDictionary", "NSMutableDictionary", "initWithObjects:forKeys:count:", {pair, pair + 4, 1});
            kinds("NSArray", "NSMutableArray", "initWithObjects:", {0}, "nothing in an ");
            {
                void* const counted = send(static_cast<Class>(send(objc_getClass("NSCountedSet"), "alloc", {})),
                                           "initWithObjects:", {a, a, b, 0});
                using Count = unsigned long (*)(void*, SEL, const void*);
                SEL const count = sel_registerName("countForObject:");
                printf("  a counted set: %lu\n", class_respondsToSelector(object_getClass(static_cast<id>(counted)), count)
                                                      ? reinterpret_cast<Count>(objc_msgSend)(counted, count, CFSTR("a")) : 0ul);
            }
            // -stringByAppendingFormat: answers a string that is not to be
            // written to, whatever the string it is asked of.
            for (const char* name : {"NSString", "NSMutableString"}) {
                void* const from = send(static_cast<Class>(send(objc_getClass(name), "alloc", {})), "initWithFormat:", {line, a, 7});
                void* const made = send(static_cast<Class>(from), "stringByAppendingFormat:", {line, b, 8});
                void* const copy = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(made, sel_registerName("copy"));
                printf("  appended to an %s: %s, %s\n", name, text(made).c_str(), copy == made ? "its own copy" : "its copy is another");
            }
            // And from an override to the class above it: the receiver and
            // that class, whose address the send is given for a receiver.
            memory.write<uint32_t>(scratch, word(class_createInstance(listed, 0)));
            memory.write<uint32_t>(scratch + 4, word(listed));
            to_super = scratch;
            idx = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSendSuper"));
            const uint32_t t = word(CFSTR("t")), no = word(CFSTR("no"));
            say("titles to super", send(listed, alert, {t, t, 0, no, word(CFSTR("a")), word(CFSTR("b")), 0}));
            say("no titles to super", send(listed, alert, {t, t, 0, no, 0}));
            say("members to super", send(listed, "initWithObjects:", {word(CFSTR("a")), word(CFSTR("b")),
                                                                      word(CFSTR("c")), 0}));
            say("a format to super", send(listed, "initWithFormat:", {word(CFSTR("%d%% of %@")), 3, word(CFSTR("b"))}));
            return 0;
        }
