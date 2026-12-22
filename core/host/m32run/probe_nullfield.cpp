// Part of core/host/m32run.cpp: main's probe --nullfield.
        if (do_nullfield) {
            hdr("a field of a null object");
            // A guest that reads a field of a null object faults at that load,
            // as a device does: the null page is never the guest's to read.
            // The host's page can be -- the image's first segment drags it in
            // where it starts at 0x1000 on a 16 KB host page -- so the loader
            // fills what the host maps of it with a poison word, which is what
            // the bridge's own reads find there, and the engines ask before
            // every guest load. Two routines, assembled for ARM and for Thumb
            // and lowered where the interpreter arrives in them:
            //
            //   flag:   ldrb r3, [r0, #0x16e] ; mov r0, r3 ; bx lr
            //   follow: ldr r0, [r0, #4] ; ldrb r0, [r0, #8] ; bx lr
            //
            // each entered with r0 = 0: both fault at the load from null.
            static const uint32_t kArm[] = {
                0xe5d0316e, 0xe1a00003, 0xe12fff1e, 0xe320f000,
                0xe5900004, 0xe5d00008, 0xe12fff1e, 0xe320f000,
            };
            static const uint16_t kThumb[] = {
                0xf890, 0x316e, 0x4618, 0x4770, 0xbf00, 0xbf00, 0xbf00, 0xbf00,
                0x6840, 0x7a00, 0x4770, 0xbf00,
            };
            // And every form of load a guest has, each `mov r0, #0 ; mov r2,
            // #1 ; <the load, from r0> ; mov r0, r2 ; bx lr`: a load that reads
            // the page answers what it read, or 1 where it loads no core
            // register, and one that faults stops at its own pc with the
            // address it asked for -- by the interpreter, and by a block of
            // the JIT's under IOS32_ENGINE=jit. Then the same with a SIGSEGV
            // handler of the guest's own (kSegv), which records what it was
            // told, sets r2 to 42 in the context and moves its pc past the
            // load -- four bytes, or two where the CPSR says Thumb -- so that a
            // form that faulted and was resumed answers 42.
            struct Form {
                const char* name;
                uint32_t words[5];
            };
            static const Form kForms[] = {
                {"ldr r2, [r0, #0x10]", {0xe3a00000, 0xe3a02001, 0xe5902010, 0xe1a00002, 0xe12fff1e}},
                {"vldr d0, [r0, #0x10]", {0xe3a00000, 0xe3a02001, 0xed900b04, 0xe1a00002, 0xe12fff1e}},
                {"ldm r0, {r2, r3}", {0xe3a00000, 0xe3a02001, 0xe890000c, 0xe1a00002, 0xe12fff1e}},
                {"ldrd r2, r3, [r0, #0x10]", {0xe3a00000, 0xe3a02001, 0xe1c021d0, 0xe1a00002, 0xe12fff1e}},
                {"vldmia r0, {d0, d1}", {0xe3a00000, 0xe3a02001, 0xec900b04, 0xe1a00002, 0xe12fff1e}},
                {"vld1.64 {d0}, [r0]", {0xe3a00000, 0xe3a02001, 0xf42007cf, 0xe1a00002, 0xe12fff1e}},
                {"ldrex r2, [r0]", {0xe3a00000, 0xe3a02001, 0xe1902f9f, 0xe1a00002, 0xe12fff1e}},
            };
            // movs r0, #0 ; movs r2, #1 ; ldr r2, [r0, #16] ; mov r0, r2 ; bx lr
            static const uint16_t kThumbForm[] = {0x2000, 0x2201, 0x6902, 0x4610, 0x4770, 0xbf00};
            // What the handler writes, at kTold: the signal, si_code, si_addr,
            // the context's pc, its CPSR, how many times it ran, and the fault
            // status.
            static const uint32_t kSegv[] = {
                0xe300cf00, 0xe34bc600, 0xe58c0010, 0xe5910008, 0xe58c0014, 0xe5910018,
                0xe58c0018, 0xe592301c, 0xe5930004, 0xe58c0028, 0xe5930048, 0xe58c001c,
                0xe593104c, 0xe58c1020, 0xe3110020, 0x02800004, 0x12800002, 0xe5830048,
                0xe3a0002a, 0xe5830014, 0xe59c0024, 0xe2800001, 0xe58c0024, 0xe12fff1e,
            };
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            const uint32_t arm_code = scratch, thumb_code = scratch + 0x400;
            memcpy(memory.host(arm_code), kArm, sizeof kArm);
            memcpy(memory.host(thumb_code), kThumb, sizeof kThumb);
            const uint32_t forms_code = scratch + 0x800, thumb_form = scratch + 0x900;
            const uint32_t segv = scratch + 0xA00, told = scratch + 0xF00;
            const size_t n_forms = sizeof kForms / sizeof kForms[0];
            for (size_t k = 0; k < n_forms; ++k)
                memcpy(memory.host(forms_code + uint32_t(k) * 0x20), kForms[k].words, sizeof kForms[k].words);
            memcpy(memory.host(thumb_form), kThumbForm, sizeof kThumbForm);
            memcpy(memory.host(segv), kSegv, sizeof kSegv);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, 0xC00);
            const uint32_t stack_top = scratch + 0x10000 - 256;
            // Each form's entry and its name, the Thumb one last.
            auto formAt = [&](size_t k) -> uint32_t {
                return k < n_forms ? forms_code + uint32_t(k) * 0x20 : thumb_form | 1u;
            };
            auto formName = [&](size_t k) -> std::string {
                return k < n_forms ? std::string("arm ") + kForms[k].name
                                   : std::string("thumb ldr r2, [r0, #0x10]");
            };

            const uint32_t vm_base = img.header().vm_base;
            const bool mapped = vm_base - vm_base % (uint32_t)memory.pageSize() < vm_base &&
                                vm_base > 0x170;
            printf("  the null page is %s\n",
                   !mapped ? "not mapped under this image"
                           : memory.read<uint32_t>(0x16c) == kNullPoison
                                 ? "poisoned" : "MAPPED WITH SOMETHING ELSE");
            printf("  a load from the null page faults where it is: %s\n",
                   detail::g_null_page_faults ? "yes" : "no");

            Interpreter probe(img, memory, loader);
            for (int thumb = 0; thumb < 2; ++thumb) {
                for (int follow = 0; follow < 2; ++follow) {
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().sp() = stack_top;
                    const uint32_t fn = thumb ? (thumb_code + follow * 16) | 1u
                                              : arm_code + follow * 16;
                    const StopReason r = probe.callPointer(fn, {0}, 1000);
                    char how[112];
                    if (r == StopReason::Returned) {
                        snprintf(how, sizeof how, "returns %#x", probe.cpu().r[0]);
                    } else {
                        snprintf(how, sizeof how, "is a %s touching %#x%s", stopReasonName(r),
                                 probe.faultAddr(), nullPoisonNote(probe.faultAddr()));
                    }
                    printf("  %s %s: %s\n", thumb ? "thumb" : "arm",
                           follow ? "ldr r0, [null, #4] then ldrb r0, [r0, #8]"
                                  : "ldrb r3, [null, #0x16e]",
                           how);
                }
            }
            // Every form, with nobody to answer the fault.
            for (size_t k = 0; k <= n_forms; ++k) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                const uint32_t fn = formAt(k);
                const StopReason r = probe.callPointer(fn, {}, 1000);
                char how[128];
                if (r == StopReason::Returned) {
                    snprintf(how, sizeof how, "returns %#x", probe.cpu().r[0]);
                } else {
                    snprintf(how, sizeof how, "is a %s at +%#x touching %#x", stopReasonName(r),
                             probe.stopPc() - (fn & ~1u), probe.faultAddr());
                }
                printf("  the null page, %s: %s\n", formName(k).c_str(), how);
            }

            // And the same death as a callback's, which is where the report
            // that places the address is made and where the line the log's
            // "died:" carries comes from. Last, and once: nothing of the
            // guest's runs after it.
            bridge.setDeathHandler([](ObjCBridge::Death, const char* detail) {
                printf("  died: %s\n", detail);
            });
            // A callback is refused until the session has a guest running,
            // which is its first trap that takes the bridge: time(NULL), for
            // want of any other.
            {
                const uint32_t trap = loader.trapForSymbol("_time");
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  this app has no time() to start the session with\n");
                    return 0;
                }
            }
            // Every form again as a callback, with the guest's own SIGSEGV
            // handler installed through its sigaction, and taken away after.
            {
                Interpreter maker(img, memory, loader);
                const uint32_t act = bridge.libc().heap().alloc(16);
                auto install = [&](uint32_t fn) {
                    std::string serr;
                    memory.write<uint32_t>(act + 0, fn);
                    memory.write<uint32_t>(act + 4, 0);
                    memory.write<uint32_t>(act + 8, fn ? 0x40u : 0u);  // SA_SIGINFO
                    maker.cpu().r[0] = 11;
                    maker.cpu().r[1] = act;
                    maker.cpu().r[2] = 0;
                    bridge.libc().call("_sigaction", maker, bridge, &serr);
                };
                install(segv);
                for (size_t k = 0; k <= n_forms; ++k) {
                    memset(memory.host(told), 0, 0x40);
                    const uint32_t fn = formAt(k);
                    uint64_t res = 0;
                    std::string why;
                    const bool ran = bridge.callGuestPointer(fn, {}, {}, &res, &why);
                    const uint32_t ran_handler = memory.read<uint32_t>(told + 0x24);
                    char how[256];
                    if (!ran) {
                        snprintf(how, sizeof how, "FAILED: %.160s", why.c_str());
                    } else if (!ran_handler) {
                        snprintf(how, sizeof how, "returns %#x, and the handler never ran",
                                 static_cast<uint32_t>(res));
                    } else {
                        snprintf(how, sizeof how,
                                 "returns %#x; the handler ran %u time%s, told signal %u code %u "
                                 "si_addr %#x fsr %#x, the pc at +%#x, %s",
                                 static_cast<uint32_t>(res), ran_handler, ran_handler == 1 ? "" : "s",
                                 memory.read<uint32_t>(told + 0x10), memory.read<uint32_t>(told + 0x14),
                                 memory.read<uint32_t>(told + 0x18), memory.read<uint32_t>(told + 0x28),
                                 memory.read<uint32_t>(told + 0x1c) - (fn & ~1u),
                                 (memory.read<uint32_t>(told + 0x20) & 0x20) ? "Thumb" : "ARM");
                    }
                    printf("  the null page with a SIGSEGV handler, %s: %s\n", formName(k).c_str(), how);
                }
                install(0);
            }
            uint64_t res = 0;
            std::string why;
            const bool ran = bridge.callGuestPointer(arm_code + 16, {0}, {}, &res, &why);
            const size_t at = why.find(", the address it touched");
            // The clause about the address and no more: the heap's own
            // account comes after it, and then who called whom.
            const size_t end = at == std::string::npos ? at : why.find(", heap:", at);
            printf("  the report says: %s\n",
                   ran ? "NOTHING, THE CALL RETURNED"
                       : at == std::string::npos
                             ? ("NOTHING OF THE ADDRESS, ONLY " + why).c_str()
                             : why.substr(at + 2, end == std::string::npos ? end : end - at - 2)
                                   .c_str());
            return 0;
        }
