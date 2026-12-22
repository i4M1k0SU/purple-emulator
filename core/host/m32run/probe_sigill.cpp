// Part of core/host/m32run.cpp: main's probe --sigill.
        if (do_sigill) {
            hdr("an instruction the processor refuses, handed to the guest's handler");
            // What a library that asks the processor what it has does: it
            // installs a SIGILL handler, sigsetjmp()s, runs an instruction that
            // may not be there, and comes back by siglongjmp from the handler
            // if it is not. An iPhone 5 raises SIGILL at UDF, at a read of
            // CP15 or of a floating-point register user code may not read, and
            // at what ARMv8 added (AESE), and SIGTRAP at BKPT and at the UDF a
            // compiler makes of __builtin_trap (tools/devprobe, the build of
            // traps); each is handed to the handler the guest installed for
            // it, with the siginfo and the context a device fills, by the
            // interpreter and by a block of the JIT's under IOS32_ENGINE=jit.
            //
            // Each instruction is run twice, as a callback: once by
            //
            //   push {r4, lr} ; r0 = env ; r1 = 1 ; blx sigsetjmp ; cmp r0, #0
            //   bne 1f ; <the instruction> ; mov r0, #1 ; 1: pop {r4, pc}
            //
            // with a handler (kJmp) that records what it was told and
            // siglongjmp()s back with 0x5a; and once by `mov r0, #1 ; <the
            // instruction> ; bx lr` with a handler (kSkip) that records, sets
            // r0 to 0x77 in the context, moves its pc past the instruction and
            // returns -- so that a run resumed from the context answers 0x77.
            // A Thumb instruction of one halfword is followed by a NOP, so that
            // every one is four bytes in its routine.
            //
            // `--sigill unhandled`: UDF with no handler installed, which ends
            // the session as it always did. `--sigill unsupported`: WFI, which
            // the A6 runs and the interpreter does not, with the handler
            // installed: a stop of the interpreter's own, and no signal.
            const std::string mode = sigill_mode ? sigill_mode : "";
            static const uint32_t kJmp[] = {
                0xe300cf00, 0xe34bc600, 0xe58c0010, 0xe5910008, 0xe58c0014, 0xe5910018,
                0xe58c0018, 0xe592301c, 0xe5930004, 0xe58c0028, 0xe5930048, 0xe58c001c,
                0xe593004c, 0xe58c0020, 0xe59c0024, 0xe2800001, 0xe58c0024, 0xe59c0008,
                0xe3a0105a, 0xe59cc004, 0xe12fff1c,
            };
            static const uint32_t kSkip[] = {
                0xe300cf00, 0xe34bc600, 0xe58c0010, 0xe5910008, 0xe58c0014, 0xe5910018,
                0xe58c0018, 0xe592301c, 0xe5930004, 0xe58c0028, 0xe5930048, 0xe58c001c,
                0xe593104c, 0xe58c1020, 0xe59c100c, 0xe0800001, 0xe5830048, 0xe3a00077,
                0xe583000c, 0xe59c0024, 0xe2800001, 0xe58c0024, 0xe12fff1e,
            };
            // The two routines in ARM, the instruction at word 9 of the first
            // and word 1 of the second.
            static const uint32_t kArmJmp[] = {
                0xe92d4010, 0xe300cf00, 0xe34bc600, 0xe59c0008, 0xe3a01001, 0xe59cc000,
                0xe12fff3c, 0xe3500000, 0x1a000001, 0, 0xe3a00001, 0xe8bd8010,
            };
            static const uint32_t kArmSkip[] = {0xe3a00001, 0, 0xe12fff1e};
            // And in Thumb, the instruction's two halfwords at 13 and 1.
            static const uint16_t kThumbJmp[] = {
                0xb510, 0xf640, 0x7c00, 0xf2cb, 0x6c00, 0xf8dc, 0x0008, 0x2101, 0xf8dc,
                0xc000, 0x47e0, 0x2800, 0xd102, 0, 0, 0x2001, 0xbd10, 0xbf00,
            };
            static const uint16_t kThumbSkip[] = {0x2001, 0, 0, 0x4770};
            struct Case {
                const char* name;
                bool thumb;
                uint16_t size;    // of the instruction; a halfword's is followed by a NOP
                uint32_t word;    // ARM's, or Thumb's first halfword above its second
            };
            static const Case kCases[] = {
                {"arm udf #0", false, 4, 0xe7f000f0},
                {"arm trap (udf #0xfdee)", false, 4, 0xe7ffdefe},
                {"arm bkpt #0", false, 4, 0xe1200070},
                {"arm mrc p15, 0, r0, c0, c0, 0 (MIDR)", false, 4, 0xee100f10},
                {"arm mrrc p15, 1, r0, r1, c14 (CNTVCT)", false, 4, 0xec510f1e},
                {"arm vmrs r0, mvfr0", false, 4, 0xeef70a10},
                {"arm aese.8 q0, q0", false, 4, 0xf3b00300},
                {"thumb udf #0", true, 2, 0xde00},
                {"thumb udf.w #0", true, 4, 0xf7f0a000},
                {"thumb mrc p15, 0, r0, c0, c0, 0 (MIDR)", true, 4, 0xee100f10},
                {"thumb trap (udf #0xfe)", true, 2, 0xdefe},
            };
            static const Case kUnsupported = {"arm wfi", false, 4, 0xe320f003};
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            const uint32_t jmp_handler = scratch, skip_handler = scratch + 0x80;
            const uint32_t env = scratch + 0xE00, table = scratch + 0xF00;
            memcpy(memory.host(jmp_handler), kJmp, sizeof kJmp);
            memcpy(memory.host(skip_handler), kSkip, sizeof kSkip);
            // Each case's two routines, at 0x100 apart from the last's: the
            // first at +0, the second at +0x40.
            const size_t n_cases = sizeof kCases / sizeof kCases[0];
            auto place = [&](size_t k, const Case& c) -> uint32_t {
                const uint32_t at = scratch + 0x100 + uint32_t(k) * 0x80;
                if (!c.thumb) {
                    uint32_t jmp[12], skip[3];
                    memcpy(jmp, kArmJmp, sizeof jmp);
                    memcpy(skip, kArmSkip, sizeof skip);
                    jmp[9] = skip[1] = c.word;
                    memcpy(memory.host(at), jmp, sizeof jmp);
                    memcpy(memory.host(at + 0x40), skip, sizeof skip);
                } else {
                    uint16_t jmp[18], skip[4];
                    memcpy(jmp, kThumbJmp, sizeof jmp);
                    memcpy(skip, kThumbSkip, sizeof skip);
                    const uint16_t first = c.size == 2 ? uint16_t(c.word) : uint16_t(c.word >> 16);
                    const uint16_t second = c.size == 2 ? uint16_t(0xbf00) : uint16_t(c.word);
                    jmp[13] = skip[1] = first;
                    jmp[14] = skip[2] = second;
                    memcpy(memory.host(at), jmp, sizeof jmp);
                    memcpy(memory.host(at + 0x40), skip, sizeof skip);
                }
                return at;
            };
            for (size_t k = 0; k < n_cases; ++k) place(k, kCases[k]);
            const uint32_t unsupported_at = place(n_cases, kUnsupported);
            noteCodeCopiedOutOfAnImage(scratch, 0xE00);
            // The table both handlers and the first routine read.
            memory.write<uint32_t>(table + 0x00, loader.trapForSymbol("_sigsetjmp"));
            memory.write<uint32_t>(table + 0x04, loader.trapForSymbol("_siglongjmp"));
            memory.write<uint32_t>(table + 0x08, env);

            bridge.setDeathHandler([](ObjCBridge::Death, const char* detail) {
                printf("  died: %s\n", detail);
            });
            Interpreter maker(img, memory, loader);
            {
                // The session begins at its first trap that takes the bridge.
                const uint32_t trap = loader.trapForSymbol("_time");
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                for (uint32_t& r : maker.cpu().r) r = 0;
                maker.cpu().sp() = scratch + 0x10000 - 256;
                if (idx == UINT32_MAX || !bridge.dispatch(maker, idx).handled) {
                    printf("  this app has no time() to start the session with\n");
                    return 0;
                }
            }
            const uint32_t act = bridge.libc().heap().alloc(16);
            // The guest's sigaction, for SIGILL and SIGTRAP: the handler with
            // SA_SIGINFO, or SIG_DFL.
            auto install = [&](uint32_t fn) {
                for (uint32_t sig : {4u, 5u}) {
                    std::string serr;
                    memory.write<uint32_t>(act + 0, fn);
                    memory.write<uint32_t>(act + 4, 0);
                    memory.write<uint32_t>(act + 8, fn ? 0x40u : 0u);
                    maker.cpu().r[0] = sig;
                    maker.cpu().r[1] = act;
                    maker.cpu().r[2] = 0;
                    bridge.libc().call("_sigaction", maker, bridge, &serr);
                }
            };
            // One routine as a callback, and what it and the handler said.
            auto run = [&](const Case& c, uint32_t at, bool skip) {
                memset(memory.host(table + 0x10), 0, 0x30);
                memory.write<uint32_t>(table + 0x0C, c.size == 2 ? 2u : 4u);
                const uint32_t base = at + (skip ? 0x40 : 0);
                const uint32_t insn = base + (skip ? (c.thumb ? 2u : 4u) : (c.thumb ? 26u : 36u));
                uint64_t res = 0;
                std::string why;
                const uint64_t before = bridge.signalsDelivered();
                const bool ran = bridge.callGuestPointer(base | (c.thumb ? 1u : 0u), {}, {}, &res, &why);
                const uint32_t times = memory.read<uint32_t>(table + 0x24);
                char how[320];
                if (!ran) {
                    snprintf(how, sizeof how, "stopped, %llu signal%s delivered: %.200s",
                             (unsigned long long)(bridge.signalsDelivered() - before),
                             bridge.signalsDelivered() - before == 1 ? "" : "s", why.c_str());
                } else if (!times) {
                    snprintf(how, sizeof how, "returns %#x, and the handler never ran",
                             static_cast<uint32_t>(res));
                } else {
                    const uint32_t si_addr = memory.read<uint32_t>(table + 0x18);
                    const uint32_t pc = memory.read<uint32_t>(table + 0x1c);
                    snprintf(how, sizeof how,
                             "returns %#x; the handler ran %u time%s, told signal %u code %u, si_addr %s, "
                             "the pc %s, %s",
                             static_cast<uint32_t>(res), times, times == 1 ? "" : "s",
                             memory.read<uint32_t>(table + 0x10), memory.read<uint32_t>(table + 0x14),
                             si_addr == insn ? "the instruction" : "ELSEWHERE",
                             pc == insn ? "on the instruction" : "ELSEWHERE",
                             (memory.read<uint32_t>(table + 0x20) & 0x20) ? "Thumb" : "ARM");
                    if (si_addr != insn || pc != insn) {
                        printf("    (the instruction at %#x; si_addr %#x, the pc %#x)\n", insn, si_addr, pc);
                    }
                }
                printf("  %s, %s: %s\n", c.name,
                       skip ? "a handler that moves the pc and returns" : "sigsetjmp and siglongjmp", how);
            };
            if (mode == "unhandled") {
                install(0);
                run(kCases[0], scratch + 0x100, true);
                return 0;
            }
            if (mode == "unsupported") {
                install(skip_handler);
                run(kUnsupported, unsupported_at, true);
                return 0;
            }
            install(jmp_handler);
            for (size_t k = 0; k < n_cases; ++k) run(kCases[k], scratch + 0x100 + uint32_t(k) * 0x80, false);
            install(skip_handler);
            for (size_t k = 0; k < n_cases; ++k) run(kCases[k], scratch + 0x100 + uint32_t(k) * 0x80, true);
            install(0);
            printf("  signals delivered: %llu\n", (unsigned long long)bridge.signalsDelivered());
            return 0;
        }
