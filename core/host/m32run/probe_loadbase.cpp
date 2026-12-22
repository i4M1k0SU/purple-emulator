// Part of core/host/m32run.cpp: main's probe --loadbase.
        if (do_loadbase) {
            hdr("a load into its own base register");
            // `ldr r0, [r0], #4` names one register as the base to step and as
            // the place the word goes. The register ends as the word. Each
            // routine below is one such load and a return, assembled for ARM
            // and for Thumb, lowered where the engine arrives in it and run
            // by the interpreter and then, in the binary that has one
            // (build/m32run-jit, IOS32_JIT), by the JIT; beside them are the same
            // loads with a base of their own, whose write-back has to be
            // there still, and a store, which has only the base to leave.
            struct Case {
                const char* text;
                uint32_t arm;        // the ARM word
                uint32_t thumb;      // the Thumb-2 pair, first halfword high
                uint32_t index;      // r1 where it is an index and not a base
            };
            static const Case kCases[] = {
                {"ldr r0, [r0], #0",       0xe4900000, 0xf8500b00, 0},
                {"ldrb r0, [r0], #0",      0xe4d00000, 0xf8100b00, 0},
                {"ldr r0, [r0, #0]!",      0xe5b00000, 0xf8500f00, 0},
                {"ldr r0, [r0], #4",       0xe4900004, 0xf8500b04, 0},
                {"ldr r0, [r0, #4]!",      0xe5b00004, 0xf8500f04, 0},
                {"ldr r0, [r0], #-4",      0xe4100004, 0xf8500904, 0},
                {"ldrh r0, [r0], #2",      0xe0d000b2, 0xf8300b02, 0},
                {"ldrsb r0, [r0, #1]!",    0xe1f000d1, 0xf9100f01, 0},
                {"ldrsh r0, [r0], #2",     0xe0d000f2, 0xf9300b02, 0},
                {"ldr r0, [r0], r1",       0xe6900001, 0,          4},
                {"ldr r0, [r0, r1]!",      0xe7b00001, 0,          4},
                {"ldrd r0, r1, [r0], #8",  0xe0c000d8, 0xe8f00102, 0},
                {"ldrd r0, r1, [r1], #8",  0xe0c100d8, 0xe8f10102, 0},
                {"ldrd r0, r1, [r1, #8]!", 0xe1e100d8, 0xe9f10102, 0},
                // A base of its own: stepped as it always was.
                {"ldr r0, [r1], #4",       0xe4910004, 0xf8510b04, 0},
                {"ldr r0, [r1, #4]!",      0xe5b10004, 0xf8510f04, 0},
                {"ldrb r0, [r1], #1",      0xe4d10001, 0xf8110b01, 0},
                {"ldrd r0, r1, [r2], #8",  0xe0c200d8, 0xe8f20102, 0},
                // A store of the base through itself: the old base is what is
                // written, and the new one what is left.
                {"str r0, [r0, #16]!",     0xe5a00010, 0xf8400f10, 0},
                {"str r0, [r0], #16",      0xe4800010, 0xf8400b10, 0},
            };
            const size_t n_cases = sizeof kCases / sizeof kCases[0];
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            // Eight bytes a routine in either set: the load and `bx lr`, the
            // Thumb one padded with a nop.
            const uint32_t arm_code = scratch, thumb_code = scratch + 0x400;
            for (size_t i = 0; i < n_cases; ++i) {
                memory.write<uint32_t>(arm_code + i * 8, kCases[i].arm);
                memory.write<uint32_t>(arm_code + i * 8 + 4, 0xe12fff1eu);
                memory.write<uint16_t>(thumb_code + i * 8, kCases[i].thumb >> 16);
                memory.write<uint16_t>(thumb_code + i * 8 + 2, kCases[i].thumb & 0xFFFF);
                memory.write<uint16_t>(thumb_code + i * 8 + 4, 0x4770);
                memory.write<uint16_t>(thumb_code + i * 8 + 6, 0xbf00);
            }
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, 0x800);
            const uint32_t data = scratch + 0xA00;
            static const uint32_t kWords[] = {0x0BADC0DEu, 0x600DF00Du, 0x8899AAF7u,
                                              0x11223344u, 0x55667788u};
            const uint32_t stack_top = scratch + 0x10000 - 256;
            printf("  the words are at %#x\n", data);

            const int kEngines = IOS32_JIT ? 2 : 1;
            for (int engine = 0; engine < kEngines; ++engine) {
                Interpreter probe(img, memory, loader);
#if IOS32_JIT
                // Whatever IOS32_ENGINE gave the run, an engine here is the one it is
                // called: the interpreter is the interpreter, and a JIT is the one
                // made for the probe below.
                probe.setJit(0);
                std::unique_ptr<Jit> jit;
                if (engine == 1) {
                    jit.reset(new Jit(probe));
                    if (!jit->available()) {
                        printf("  jit unavailable: %s\n", jit->whyNot());
                        break;
                    }
                }
#endif
                for (int thumb = 0; thumb < 2; ++thumb) {
                    for (size_t i = 0; i < n_cases; ++i) {
                        const Case& c = kCases[i];
                        if (thumb && !c.thumb) continue;
                        const uint32_t fn = (thumb ? thumb_code : arm_code) + i * 8;
                        // The words again each time: the stores write here.
                        auto reset = [&] {
                            for (size_t w = 0; w < 5; ++w)
                                memory.write<uint32_t>(data - 4 + w * 4, kWords[w]);
                            memory.write<uint32_t>(data + 16, 0);
                            for (uint32_t& r : probe.cpu().r) r = 0;
                            probe.cpu().sp() = stack_top;
                        };
                        reset();
                        // Every register a case may name as a base holds the
                        // address; an index holds what the table gives it.
                        const bool indexed = c.index != 0;
                        const std::vector<uint32_t> args = {data, indexed ? c.index : data, data};
                        // The same call for either engine: a JIT is the
                        // interpreter's own slices run another way, and the
                        // arrival that lowers the routine where the guest
                        // comes to it is the interpreter's in both.
                        const StopReason r = probe.callPointer(fn | (thumb ? 1u : 0u), args, 1000);
                        printf("  %s %s %s: %s r0 %#x r1 %#x r2 %#x, [+16] %#x\n",
                               engine ? "jit" : "interpreter", thumb ? "thumb" : "arm", c.text,
                               r == StopReason::Returned ? "returns" : stopReasonName(r),
                               probe.cpu().r[0], probe.cpu().r[1], probe.cpu().r[2],
                               memory.read<uint32_t>(data + 16));
                    }
                }
#if IOS32_JIT
                if (jit) {
                    const Jit::Stats st = jit->stats();
                    printf("  the jit compiled %llu instruction(s) and left %llu to the "
                           "interpreter\n",
                           (unsigned long long)st.run_records,
                           (unsigned long long)st.interpreted);
                }
#endif
            }
            return 0;
        }
