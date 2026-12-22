// Part of core/host/m32run.cpp: main's probe --trampgaps.
        if (do_trampgaps) {
            hdr("a guest's method with a long double, an array, a bitfield or a union");
            // A method of the guest's gets a trampoline -- the function a
            // framework calls it through -- only where its encoding can be
            // carried. Four shapes could not be, and their methods were left
            // off the host's class: a `long double` (D), an array parameter
            // ([4i], which C passes as a pointer), a struct with bitfields
            // (NSDecimal is one) and a union taken or returned by value.
            //
            // The methods are guest code on a class under NSObject, put there
            // with class_addMethod as a guest's own are, and each is called
            // from this side through objc_msgSend typed as the host's
            // compiler types it. An argument's method writes the words it was
            // entered with into a cell; a return's answers words of its own.
            // The words are compared with what iOS's armv7 convention says
            // they are (clang -target armv7-apple-ios5): a long double in two
            // words wherever the next two are, an array as an address, a run
            // of bitfields as its bytes, a wide struct or union spread over
            // r2, r3 and the stack or returned through a pointer in r0.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0EC0000u, span = 0x8000u;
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

            // Guest code: a run of ARM words, the last of them a literal the
            // first instruction loads into ip (`ldr ip, [pc, #4n-8]`).
            uint32_t code_at = scratch;
            auto code = [&](std::initializer_list<uint32_t> words) {
                const uint32_t at = code_at;
                for (uint32_t w : words) {
                    memory.write<uint32_t>(code_at, w);
                    code_at += 4;
                }
                code_at = (code_at + 15) & ~15u;
                return at;
            };
            const uint32_t kBxLr = 0xe12fff1eu;
            const uint32_t cell = scratch + 0x1000;      // what an argument's method saw
            const uint32_t source = scratch + 0x1100;    // what a wide return answers
            const uint32_t garray = scratch + 0x1200;    // an array of the guest's own
            uint64_t pi_bits;
            {
                const double pi = 3.14159265358979323846;
                memcpy(&pi_bits, &pi, 8);
            }
            // -ld: `ldr r0, [pc, #4]; ldr r1, [pc, #4]; bx lr; lo; hi`
            const uint32_t ld_fn = code({0xe59f0004u, 0xe59f1004u, kBxLr,
                                         static_cast<uint32_t>(pi_bits),
                                         static_cast<uint32_t>(pi_bits >> 32)});
            // -setLd: `ldr ip; stm ip, {r2, r3}; bx lr`
            const uint32_t set_ld_fn = code({0xe59fc004u, 0xe88c000cu, kBxLr, cell});
            // -setIndex:ld: the double's low word in r3 and its high on the
            // stack: `ldr ip; str r2,[ip]; str r3,[ip,#4]; ldr r3,[sp]; str r3,[ip,#8]`
            const uint32_t split_fn = code({0xe59fc010u, 0xe58c2000u, 0xe58c3004u, 0xe59d3000u,
                                            0xe58c3008u, kBxLr, cell});
            // -readValues: the address, v[0] and v[3], nothing written.
            const uint32_t read_fn = code({0xe59fc014u, 0xe58c2000u, 0xe5923000u, 0xe58c3004u,
                                           0xe592300cu, 0xe58c3008u, kBxLr, cell});
            // -fillValues: the same, and 99 into v[1].
            const uint32_t fill_fn = code({0xe59fc01cu, 0xe58c2000u, 0xe5923000u, 0xe58c3004u,
                                           0xe592300cu, 0xe58c3008u, 0xe3a03063u, 0xe5823004u,
                                           kBxLr, cell});
            // -flags: `mov r0, #5; bx lr`
            const uint32_t flags_fn = code({0xe3a00005u, kBxLr});
            // -setFlags: `ldr ip; str r2, [ip]; bx lr`
            const uint32_t set_flags_fn = code({0xe59fc004u, 0xe58c2000u, kBxLr, cell});
            // -setDecimal: r2, r3 and three words of the stack.
            const uint32_t set_dec_fn = code({0xe59fc020u, 0xe58c2000u, 0xe58c3004u, 0xe59d3000u,
                                              0xe58c3008u, 0xe59d3004u, 0xe58c300cu, 0xe59d3008u,
                                              0xe58c3010u, kBxLr, cell});
            // -decimal: twenty bytes from `source` to where r0 points.
            const uint32_t dec_fn = code({0xe59fc018u, 0xe89c000eu, 0xe880000eu, 0xe59c100cu,
                                          0xe580100cu, 0xe59c1010u, 0xe5801010u, kBxLr, source});
            // -setBoth: sixteen bytes in r2, r3 and two words of the stack.
            const uint32_t set_union_fn = code({0xe59fc018u, 0xe58c2000u, 0xe58c3004u, 0xe59d3000u,
                                                0xe58c3008u, 0xe59d3004u, 0xe58c300cu, kBxLr,
                                                cell});
            // -both: sixteen bytes from `source` to where r0 points.
            const uint32_t union_fn = code({0xe59fc010u, 0xe89c000eu, 0xe880000eu, 0xe59c100cu,
                                            0xe580100cu, kBxLr, source});
            noteCodeCopiedOutOfAnImage(scratch, code_at - scratch);
            for (uint32_t fn = scratch; fn < code_at; fn += 16) {
                // Each entry once, by pointer, so that it is lowered in the
                // instruction set it is written in. The longer ones span
                // more than one sixteen-byte step; only an entry is called.
                bool entry = false;
                for (uint32_t f : {ld_fn, set_ld_fn, split_fn, read_fn, fill_fn, flags_fn,
                                   set_flags_fn, set_dec_fn, dec_fn, set_union_fn, union_fn})
                    entry = entry || f == fn;
                if (!entry) continue;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                // r0 and r2 at memory that may be read and written, for the
                // methods that go through them.
                if (probe.callPointer(fn, {scratch + 0x1800, 0, scratch + 0x1800}, 1000) !=
                    StopReason::Returned) {
                    printf("  the guest's code at %#x did not run\n", fn);
                    return 1;
                }
            }
            memset(memory.host(scratch + 0x1000), 0, 0x1000);

            Class cls = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32TrampGaps", 0);
            if (!cls) {
                printf("  the host class could not be made\n");
                return 1;
            }
            objc_registerClassPair(cls);
            uint32_t carried = 0, wanted = 0;
            auto add = [&](const char* sel, uint32_t fn, const char* types) {
                call("_class_addMethod", {bridge.handleFor((void*)cls), bridge.guestSelector(sel),
                                          fn, text(types)});
                ++wanted;
                // A method whose encoding is refused is not put on the class.
                const bool there = class_getInstanceMethod(cls, sel_registerName(sel)) != nullptr;
                if (there) ++carried;
                return there;
            };
            const bool has_ld = add("ld", ld_fn, "D8@0:4");
            const bool has_set_ld = add("setLd:", set_ld_fn, "v16@0:4D8");
            const bool has_split = add("setIndex:ld:", split_fn, "v20@0:4i8D12");
            const bool has_read = add("readValues:", read_fn, "v12@0:4[4i]8");
            const bool has_fill = add("fillValues:", fill_fn, "v12@0:4[4i]8");
            const bool has_flags = add("flags", flags_fn, "{?=b1b1b1}8@0:4");
            const bool has_set_flags = add("setFlags:", set_flags_fn, "v12@0:4{?=b1b1b1}8");
            const bool has_set_dec = add("setDecimal:", set_dec_fn, "v28@0:4{?=b8b4b1b1b18[8S]}8");
            const bool has_dec = add("decimal", dec_fn, "{?=b8b4b1b1b18[8S]}8@0:4");
            const bool has_set_union =
                add("setBoth:", set_union_fn, "v24@0:4(?=[16c]{?=[8c][8c]})8");
            const bool has_union = add("both", union_fn, "(?=[16c]{?=[8c][8c]})8@0:4");
            printf("  %u of %u methods have a trampoline\n", carried, wanted);
            num("every method is on the host's class (1)", carried == wanted);

            void* object = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)((void*)cls,
                                                                      sel_registerName("alloc")),
                sel_registerName("init"));
            auto word = [&](uint32_t k) { return memory.read<uint32_t>(cell + 4 * k); };
            auto clear = [&] { memset(memory.host(cell), 0, 64); };

            // ---- a long double
            {
                long double got = 0;
                if (has_ld)
                    got = reinterpret_cast<long double (*)(void*, SEL)>(objc_msgSend)(
                        object, sel_registerName("ld"));
                uint64_t bits = 0;
                const double as_double = static_cast<double>(got);
                memcpy(&bits, &as_double, 8);
                num("a long double is returned from r0 and r1 (1)", has_ld && bits == pi_bits);
                clear();
                if (has_set_ld)
                    reinterpret_cast<void (*)(void*, SEL, long double)>(objc_msgSend)(
                        object, sel_registerName("setLd:"), (long double)3.14159265358979323846);
                num("...and taken in r2 and r3 (1)",
                    has_set_ld && word(0) == static_cast<uint32_t>(pi_bits) &&
                        word(1) == static_cast<uint32_t>(pi_bits >> 32));
                clear();
                if (has_split)
                    reinterpret_cast<void (*)(void*, SEL, int, long double)>(objc_msgSend)(
                        object, sel_registerName("setIndex:ld:"), 7,
                        (long double)3.14159265358979323846);
                num("...or in r3 and the stack, after an int (1)",
                    has_split && word(0) == 7 && word(1) == static_cast<uint32_t>(pi_bits) &&
                        word(2) == static_cast<uint32_t>(pi_bits >> 32));
            }

            // ---- an array parameter
            {
                // The guest's own array, handed back to it: the same word.
                for (uint32_t k = 0; k < 4; ++k) memory.write<uint32_t>(garray + 4 * k, 100 + k);
                clear();
                if (has_fill)
                    reinterpret_cast<void (*)(void*, SEL, int*)>(objc_msgSend)(
                        object, sel_registerName("fillValues:"),
                        reinterpret_cast<int*>(memory.host(garray)));
                num("an array of the guest's own arrives as its address (1)",
                    has_fill && word(0) == garray && word(1) == 100 && word(2) == 103 &&
                        memory.read<uint32_t>(garray + 4) == 99);
                // The caller's array: lent, read, and what the guest wrote
                // copied back.
                int values[4] = {10, 20, 30, 40};
                clear();
                if (has_fill)
                    reinterpret_cast<void (*)(void*, SEL, int*)>(objc_msgSend)(
                        object, sel_registerName("fillValues:"), values);
                num("the caller's array is read by the guest (1)",
                    has_fill && word(0) >= 0x1000 && word(1) == 10 && word(2) == 40);
                num("...and what the guest wrote is the caller's (1)",
                    has_fill && values[0] == 10 && values[1] == 99 && values[2] == 30 &&
                        values[3] == 40);
                // A caller's constant: a page that cannot be written. A
                // method that only reads it leaves it alone.
                void* page = mmap(nullptr, 16384, PROT_READ | PROT_WRITE,
                                  MAP_PRIVATE | MAP_ANON, -1, 0);
                bool constant_read = false;
                if (page != MAP_FAILED) {
                    int* fixed = static_cast<int*>(page);
                    fixed[0] = 1;
                    fixed[1] = 2;
                    fixed[2] = 3;
                    fixed[3] = 4;
                    mprotect(page, 16384, PROT_READ);
                    clear();
                    if (has_read)
                        reinterpret_cast<void (*)(void*, SEL, const int*)>(objc_msgSend)(
                            object, sel_registerName("readValues:"), fixed);
                    constant_read = has_read && word(1) == 1 && word(2) == 4;
                    munmap(page, 16384);
                }
                num("a constant array that is only read is not written (1)", constant_read);
            }

            // ---- bitfields
            struct Flags {
                unsigned a : 1, b : 1, c : 1;
            };
            struct Decimal {
                signed int exponent : 8;
                unsigned length : 4, negative : 1, compact : 1, reserved : 18;
                unsigned short mantissa[8];
            };
            {
                Flags got{};
                if (has_flags)
                    got = reinterpret_cast<Flags (*)(void*, SEL)>(objc_msgSend)(
                        object, sel_registerName("flags"));
                num("three bits are returned in r0 (1)",
                    has_flags && got.a == 1 && got.b == 0 && got.c == 1);
                clear();
                Flags put{};
                put.b = 1;
                put.c = 1;
                if (has_set_flags)
                    reinterpret_cast<void (*)(void*, SEL, Flags)>(objc_msgSend)(
                        object, sel_registerName("setFlags:"), put);
                num("...and taken as one byte of a word (1)",
                    has_set_flags && (word(0) & 0xff) == 6);

                Decimal d{};
                d.exponent = -3;
                d.length = 2;
                d.negative = 1;
                d.compact = 1;
                for (int k = 0; k < 8; ++k) d.mantissa[k] = static_cast<unsigned short>(0x1111 * (k + 1));
                d.reserved = 0;
                clear();
                if (has_set_dec)
                    reinterpret_cast<void (*)(void*, SEL, Decimal)>(objc_msgSend)(
                        object, sel_registerName("setDecimal:"), d);
                num("a decimal's twenty bytes arrive in r2, r3 and the stack (1)",
                    has_set_dec && sizeof(Decimal) == 20 && !memcmp(memory.host(cell), &d, 20));
                memcpy(memory.host(source), &d, 20);
                Decimal back{};
                if (has_dec)
                    back = reinterpret_cast<Decimal (*)(void*, SEL)>(objc_msgSend)(
                        object, sel_registerName("decimal"));
                num("...and are returned through the pointer in r0 (1)",
                    has_dec && !memcmp(&back, &d, 20));
            }

            // ---- a union by value
            {
                union Both {
                    char bytes[16];
                    struct {
                        char head[8], tail[8];
                    } parts;
                };
                Both u;
                for (int k = 0; k < 16; ++k) u.bytes[k] = static_cast<char>(0x41 + k);
                clear();
                if (has_set_union)
                    reinterpret_cast<void (*)(void*, SEL, Both)>(objc_msgSend)(
                        object, sel_registerName("setBoth:"), u);
                num("a union's sixteen bytes arrive in r2, r3 and the stack (1)",
                    has_set_union && !memcmp(memory.host(cell), &u, 16));
                memset(memory.host(source), 0, 32);
                for (int k = 0; k < 16; ++k) memory.write<uint8_t>(source + k, static_cast<uint8_t>(0x61 + k));
                Both back;
                memset(&back, 0, sizeof back);
                if (has_union)
                    back = reinterpret_cast<Both (*)(void*, SEL)>(objc_msgSend)(
                        object, sel_registerName("both"));
                num("...and are returned through the pointer in r0 (1)",
                    has_union && !memcmp(&back, memory.host(source), 16));
            }
            CFRelease((CFTypeRef)object);
            return 0;
        }
