// Part of core/host/m32run.cpp: main's probe --smallstret.
        if (do_smallstret) {
            hdr("a struct of four bytes or fewer that a guest's method returns");
            // iOS's armv7 convention (APCS) returns a small struct in r0 only
            // where it is "integer-like": four bytes or fewer, and nothing in
            // it that can be addressed but at offset zero -- one integer or
            // pointer, however deeply wrapped, with any bitfields. Two
            // shorts, two chars, an array, or a float on its own are not, and
            // come back through a pointer the caller passes in r0, self moved
            // along to r1 (clang -target armv7-apple-ios5: `struct { short a,
            // b; }` is `sret`, `struct { int i; }` is `i32`).
            //
            // The bridge chose by size alone. Calling a guest's method that
            // returns two shorts it put self in r0, and the guest wrote its
            // answer through that: over the first word of the receiver.
            //
            // Methods of guest code on a class under NSObject, each called
            // from this side. One that returns through r0's pointer writes
            // its word there and writes down what it was entered with; one
            // that returns in r0 loads it. For each: the fields that came
            // back, where self was, and the word at the receiver's handle
            // before and after.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0F40000u, span = 0x8000u;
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
            uint32_t text_at = scratch + 0x2000;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) return 0;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = 0;
                return bridge.dispatch(probe, idx).handled ? probe.cpu().r[0] : 0;
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-58s %d\n", what, v ? 1 : 0);
            };

            const uint32_t cell = scratch + 0x1000;
            uint32_t code_at = scratch;
            // Through the pointer in r0: `ldr ip, [pc, #16]; stm ip, {r0, r1};
            // ldr r3, [pc, #4]; str r3, [r0]; bx lr; value; cell`
            auto through = [&](uint32_t value) {
                const uint32_t at = code_at;
                for (uint32_t w : {0xe59fc010u, 0xe88c0003u, 0xe59f3004u, 0xe5803000u,
                                   0xe12fff1eu, value, cell}) {
                    memory.write<uint32_t>(code_at, w);
                    code_at += 4;
                }
                code_at = (code_at + 31) & ~31u;
                return at;
            };
            // In r0: `ldr ip, [pc, #12]; stm ip, {r0, r1}; ldr r0, [pc]; bx lr;
            // value; cell`
            auto in_r0 = [&](uint32_t value) {
                const uint32_t at = code_at;
                for (uint32_t w : {0xe59fc00cu, 0xe88c0003u, 0xe59f0000u, 0xe12fff1eu, value,
                                   cell}) {
                    memory.write<uint32_t>(code_at, w);
                    code_at += 4;
                }
                code_at = (code_at + 31) & ~31u;
                return at;
            };
            float two_and_a_half = 2.5f;
            uint32_t float_bits;
            memcpy(&float_bits, &two_and_a_half, 4);
            const uint32_t shorts_fn = through(0x56781234u);
            const uint32_t chars_fn = through(0x00004241u);
            const uint32_t float_fn = through(float_bits);
            const uint32_t int_fn = in_r0(0x12345678u);
            const uint32_t short_fn = in_r0(0x0000ABCDu);
            const uint32_t bits_fn = in_r0(5);
            noteCodeCopiedOutOfAnImage(scratch, code_at - scratch);
            for (uint32_t fn : {shorts_fn, chars_fn, float_fn, int_fn, short_fn, bits_fn}) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                if (probe.callPointer(fn, {scratch + 0x1800, 0}, 1000) != StopReason::Returned) {
                    printf("  the guest's code at %#x did not run\n", fn);
                    return 1;
                }
            }

            Class cls = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32SmallStructs", 0);
            if (!cls) {
                printf("  the host class could not be made\n");
                return 1;
            }
            objc_registerClassPair(cls);
            auto add = [&](const char* sel, uint32_t fn, const char* types) {
                call("_class_addMethod", {bridge.handleFor((void*)cls), bridge.guestSelector(sel),
                                          fn, text(types)});
                return class_getInstanceMethod(cls, sel_registerName(sel)) != nullptr;
            };
            const bool has_all = add("twoShorts", shorts_fn, "{?=SS}8@0:4") &
                                 add("twoChars", chars_fn, "{?=CC}8@0:4") &
                                 add("oneFloat", float_fn, "{?=f}8@0:4") &
                                 add("oneInt", int_fn, "{?=i}8@0:4") &
                                 add("oneShort", short_fn, "{?=S}8@0:4") &
                                 add("threeBits", bits_fn, "{?=b1b1b1}8@0:4");
            num("every method is on the host's class (1)", has_all);
            if (!has_all) return 0;
            void* object = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)((void*)cls,
                                                                      sel_registerName("alloc")),
                sel_registerName("init"));
            const uint32_t self_word = bridge.handleFor(object);
            const uint32_t isa_before = memory.read<uint32_t>(self_word);
            const uint32_t sel_word[] = {bridge.guestSelector("twoShorts"),
                                         bridge.guestSelector("twoChars"),
                                         bridge.guestSelector("oneFloat")};
            auto entered = [&](uint32_t k) { return memory.read<uint32_t>(cell + 4 * k); };
            auto clear = [&] { memset(memory.host(cell), 0, 16); };

            struct TwoShorts { unsigned short a, b; };
            struct TwoChars { unsigned char a, b; };
            struct OneFloat { float f; };
            struct OneInt { int i; };
            struct OneShort { unsigned short s; };
            struct ThreeBits { unsigned a : 1, b : 1, c : 1; };

            clear();
            const TwoShorts shorts = reinterpret_cast<TwoShorts (*)(void*, SEL)>(objc_msgSend)(
                object, sel_registerName("twoShorts"));
            num("two shorts: the fields (1)", shorts.a == 0x1234 && shorts.b == 0x5678);
            num("...self in r1, behind a pointer that is not self (1)",
                entered(1) == self_word && entered(0) != self_word && entered(0) >= 0x1000);
            num("...and the receiver's first word as it was (1)",
                memory.read<uint32_t>(self_word) == isa_before);
            (void)sel_word;

            clear();
            const TwoChars chars = reinterpret_cast<TwoChars (*)(void*, SEL)>(objc_msgSend)(
                object, sel_registerName("twoChars"));
            num("two chars: the fields, self in r1 (1)",
                chars.a == 0x41 && chars.b == 0x42 && entered(1) == self_word &&
                    entered(0) != self_word);

            clear();
            const OneFloat one = reinterpret_cast<OneFloat (*)(void*, SEL)>(objc_msgSend)(
                object, sel_registerName("oneFloat"));
            num("a float on its own: the field, self in r1 (1)",
                one.f == 2.5f && entered(1) == self_word && entered(0) != self_word);
            num("...and the receiver's first word as it was (1)",
                memory.read<uint32_t>(self_word) == isa_before);

            clear();
            const OneInt whole = reinterpret_cast<OneInt (*)(void*, SEL)>(objc_msgSend)(
                object, sel_registerName("oneInt"));
            num("one int: from r0, self in r0 (1)",
                whole.i == 0x12345678 && entered(0) == self_word);
            clear();
            const OneShort half = reinterpret_cast<OneShort (*)(void*, SEL)>(objc_msgSend)(
                object, sel_registerName("oneShort"));
            num("one short: from r0, self in r0 (1)",
                half.s == 0xABCD && entered(0) == self_word);
            clear();
            const ThreeBits bits = reinterpret_cast<ThreeBits (*)(void*, SEL)>(objc_msgSend)(
                object, sel_registerName("threeBits"));
            num("three bits: from r0, self in r0 (1)",
                bits.a == 1 && bits.b == 0 && bits.c == 1 && entered(0) == self_word);

            // The same question asked of an encoding, for a framework's
            // method the guest calls through its IMP.
            struct Asked {
                const char* encoding;
                bool through_pointer;
            };
            const Asked asked[] = {
                {"{?=SS}8@0:4", true},        {"{?=CC}8@0:4", true},
                {"{?=f}8@0:4", true},         {"{?=sc}8@0:4", true},
                {"{?=[4c]}8@0:4", true},      {"{?={?=s}{?=s}}8@0:4", true},
                {"{?=b1c}8@0:4", true},       {"(?=if)8@0:4", true},
                {"(?={?=ss}i)8@0:4", true},   {"{CGPoint=ff}8@0:4", true},
                {"{?=i}8@0:4", false},        {"{?=S}8@0:4", false},
                {"{?=C}8@0:4", false},        {"{?=^v}8@0:4", false},
                {"{?=:}8@0:4", false},        {"{?={?=i}}8@0:4", false},
                {"{?=b1b1b1}8@0:4", false},   {"{?=b16b16}8@0:4", false},
                {"{?=cb1}8@0:4", false},      {"(?=ic)8@0:4", false},
                {"(?=(?=ic)s)8@0:4", false},  {"i8@0:4", false},
                {"f8@0:4", false},            {"v8@0:4", false},
            };
            uint32_t right = 0;
            for (const Asked& a : asked) {
                const bool got = ObjCBridge::methodReturnsThroughPointer(a.encoding);
                if (got == a.through_pointer) ++right;
                else printf("  %s: answered %d\n", a.encoding, got ? 1 : 0);
            }
            printf("  %zu encodings asked\n", sizeof asked / sizeof asked[0]);
            num("each encoding is answered as armv7's compiler returns it (1)",
                right == sizeof asked / sizeof asked[0]);
            CFRelease((CFTypeRef)object);
            return 0;
        }
