// Part of core/host/m32run.cpp: main's probe --boolreturn.
        if (do_boolreturn) {
            hdr("a BOOL a guest's method answers a framework with");
            // A guest's BOOL is a signed char and YES is any byte that is
            // not zero: `return orientation & supported;` answers 2, and a
            // caller on a 32-bit device took that for YES. A caller on this
            // side reads a bool, which holds 0 or 1 and nothing else, and
            // reads the 2 as whatever the expression it is in makes of it.
            // So a trampoline whose registered return is `B` writes 0 or 1,
            // and one registered `c` hands the byte on: nothing declared
            // that a BOOL, and it may be a char. See guestBoolAsThisSides.
            //
            // The methods are guest code, `mov r0, #n; bx lr`, put on a host
            // class under NSObject with class_replaceMethod as a guest's own
            // are, each run once through a pointer first (see --ptrreturn).
            // Three are spelled `B` or `c` as the guest spells them and
            // named by selectors nothing on this side declares; one is
            // -isEqual:, which the guest spells `c` and NSObject declares
            // `B`, and that is the case a framework meets.
            //
            // Each answer is read as a byte, which says exactly what the
            // trampoline wrote, and the `B` ones as a bool in the shape a
            // caller here has: `if (pending || !accepts) refused`.
            //
            // IOS32_GUEST_BOOL=0 is the arm in which the `B` goes out as the
            // guest's word.
            const uint32_t scratch = 0xC0F10000u, span = 0x8000u;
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
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            uint32_t text_at = scratch + 0x2000;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            // `mov r0, #imm` with ARM's rotated immediate, then `bx lr`.
            uint32_t code_at = scratch;
            auto answers = [&](uint32_t mov) {
                const uint32_t at = code_at;
                memory.write<uint32_t>(at, mov);
                memory.write<uint32_t>(at + 4, 0xe12fff1eu);
                code_at += 16;
                return at;
            };
            const uint32_t two_fn = answers(0xe3a00002u);    // mov r0, #2
            const uint32_t zero_fn = answers(0xe3a00000u);   // mov r0, #0
            const uint32_t page_fn = answers(0xe3a00c01u);   // mov r0, #0x100
            noteCodeCopiedOutOfAnImage(scratch, code_at - scratch);
            for (uint32_t fn = scratch; fn < code_at; fn += 16) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = scratch + 0x7000;
                const StopReason r = probe.callPointer(fn, {0}, 1000);
                if (r != StopReason::Returned) {
                    printf("  the guest's code at %#x did not run: %s\n", fn, stopReasonName(r));
                    return 1;
                }
            }
            Class cls = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32BoolReturn", 0);
            if (!cls) {
                printf("  the host class could not be made\n");
                return 1;
            }
            objc_registerClassPair(cls);
            auto replace = [&](const char* sel, uint32_t fn, const char* types) {
                call("_class_replaceMethod", {bridge.handleFor((void*)cls),
                                              bridge.guestSelector(sel), fn, text(types)});
            };
            replace("probeAcceptsTwo", two_fn, "B8@0:4");
            replace("probeAcceptsNone", zero_fn, "B8@0:4");
            replace("probeAcceptsLowByteZero", page_fn, "B8@0:4");
            replace("probeCharTwo", two_fn, "c8@0:4");
            replace("isEqual:", two_fn, "c12@0:4@8");

            using Make = void* (*)(void*, SEL);
            void* object = reinterpret_cast<Make>(objc_msgSend)((void*)cls, sel_registerName("alloc"));
            object = reinterpret_cast<Make>(objc_msgSend)(object, sel_registerName("init"));
            // The byte the trampoline handed back.
            auto byte = [&](const char* sel) -> int {
                using Ask = unsigned char (*)(void*, SEL);
                return reinterpret_cast<Ask>(objc_msgSend)(object, sel_registerName(sel));
            };
            auto row = [&](const char* what, int v) { printf("  %-52s %d\n", what, v); };
            row("a B method that answers 2, as a byte (1)", byte("probeAcceptsTwo"));
            row("a B method that answers 0 (0)", byte("probeAcceptsNone"));
            row("a B method that answers 0x100: its byte is zero (0)",
                byte("probeAcceptsLowByteZero"));
            row("a c method that answers 2: the char it is (2)", byte("probeCharTwo"));
            {
                using Ask = unsigned char (*)(void*, SEL, void*);
                row("-isEqual:, c to the guest and B to NSObject (1)",
                    reinterpret_cast<Ask>(objc_msgSend)(object, sel_registerName("isEqual:"),
                                                        object));
            }
            // And as the bool a caller on this side reads, in the shape that
            // read a 2 as a refusal. `pending` is not known to the compiler.
            {
                using Ask = bool (*)(void*, SEL);
                volatile bool pending = false;
                const bool accepts =
                    reinterpret_cast<Ask>(objc_msgSend)(object, sel_registerName("probeAcceptsTwo"));
                int accepted = 1;
                if (pending || !accepts) accepted = 0;
                row("...asked `if (pending || !accepts)`: accepted (1)", accepted);
            }
            // The rule itself, for the bytes no method above answers.
            row("the rule: 0x80 (1)", static_cast<int>(guestBoolAsThisSides(0x80)));
            row("the rule: 0xffffff00 (0)", static_cast<int>(guestBoolAsThisSides(0xffffff00u)));
            row("the rule: 1 (1)", static_cast<int>(guestBoolAsThisSides(1)));
            CFRelease((CFTypeRef)object);
            return 0;
        }
