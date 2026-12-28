// Part of core/host/m32run.cpp: main's probe --containers.
        if (do_containers) {
            // The callbacks of a guest's own that core/host/containers_probe.mm
            // makes its containers with. Each writes what it was called with
            // to a log and does the least it can: the code clang makes for
            // armv7 of
            //
            //   #define LOG ((volatile u*)0xC0F02000u)
            //   #define CELLS ((volatile u*)0xC0F01F00u)
            //   inline void note(u kind, const void* a, const void* b) {
            //       u n = LOG[0];
            //       LOG[1 + 3 * n] = kind; LOG[2 + 3 * n] = (u)a; LOG[3 + 3 * n] = (u)b;
            //       LOG[0] = n + 1;
            //   }
            //   const void* Retain(void* x, const void* p) { note(1, p, 0); return p; }
            //   const void* Copy(void* x, const u* p) {
            //       note(2, p, 0);
            //       u* made = (u*)CELLS[0];
            //       CELLS[0] = (u)(made + 2);
            //       made[0] = p[0]; made[1] = p[1] + 10;
            //       return made;
            //   }
            //   void Release(void* x, const void* p) { note(3, p, 0); }
            //   unsigned char Equal(const u* a, const u* b) { note(4, a, b); return a[0] == b[0]; }
            //   u Hash(const u* p) { note(5, p, 0); return *(const unsigned char*)p; }
            //   unsigned char KeyEqual(const void* a, const void* b) {
            //       note(4, a, b);
            //       u one = ((Send)CELLS[1])(a, CELLS[2]);
            //       return one == ((Send)CELLS[1])(b, CELLS[2]);
            //   }
            //   u KeyHash(const void* p) { note(5, p, 0); return ((Send)CELLS[1])(p, CELLS[2]); }
            static const uint32_t kCode[] = {
                // Retain
                0xe3029000u, 0xe1a00001u, 0xe34c90f0u, 0xe3a01001u, 0xe5992000u, 0xe0823082u,
                0xe0893103u, 0xe5831004u, 0xe3a01000u, 0xe5830008u, 0xe583100cu, 0xe2821001u,
                0xe5891000u, 0xe12fff1eu,
                // Copy
                0xe3029000u, 0xe3a02002u, 0xe34c90f0u, 0xe5990000u, 0xe0803080u, 0xe2800001u,
                0xe0893103u, 0xe5832004u, 0xe3a02000u, 0xe5831008u, 0xe583200cu, 0xe5890000u,
                0xe5190100u, 0xe2802008u, 0xe5092100u, 0xe5912000u, 0xe5802000u, 0xe5911004u,
                0xe281100au, 0xe5801004u, 0xe12fff1eu,
                // Release
                0xe3029000u, 0xe3a00003u, 0xe34c90f0u, 0xe5992000u, 0xe0823082u, 0xe0893103u,
                0xe5830004u, 0xe3a00000u, 0xe5831008u, 0xe583000cu, 0xe2820001u, 0xe5890000u,
                0xe12fff1eu,
                // Equal
                0xe3029000u, 0xe3a03004u, 0xe34c90f0u, 0xe599c000u, 0xe08c208cu, 0xe0892102u,
                0xe5823004u, 0xe5820008u, 0xe582100cu, 0xe28c2001u, 0xe5892000u, 0xe5911000u,
                0xe5900000u, 0xe0400001u, 0xe16f0f10u, 0xe1a002a0u, 0xe12fff1eu,
                // Hash
                0xe3029000u, 0xe3a01005u, 0xe34c90f0u, 0xe5992000u, 0xe0823082u, 0xe0893103u,
                0xe5831004u, 0xe3a01000u, 0xe5830008u, 0xe583100cu, 0xe2821001u, 0xe5891000u,
                0xe5d00000u, 0xe12fff1eu,
                // KeyEqual
                0xe92d40f0u, 0xe28d700cu, 0xe3016f04u, 0xe1a04001u, 0xe34c60f0u, 0xe3a05004u,
                0xe1a01006u, 0xe5b120fcu, 0xe0823082u, 0xe2822001u, 0xe0813103u, 0xe5835004u,
                0xe5830008u, 0xe583400cu, 0xe5812000u, 0xe5962000u, 0xe5961004u, 0xe12fff32u,
                0xe5962000u, 0xe1a05000u, 0xe5961004u, 0xe1a00004u, 0xe12fff32u, 0xe0450000u,
                0xe16f0f10u, 0xe1a002a0u, 0xe8bd80f0u,
                // KeyHash
                0xe3019f04u, 0xe3a03005u, 0xe34c90f0u, 0xe1a02009u, 0xe5b2c0fcu, 0xe08c108cu,
                0xe0821101u, 0xe5813004u, 0xe3a03000u, 0xe5810008u, 0xe581300cu, 0xe28c1001u,
                0xe5821000u, 0xe5992000u, 0xe5991004u, 0xe12fff12u,
            };
            const uint32_t scratch = 0xC0F00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t code = scratch + 0x1000, cells = scratch + 0x1f00, log = scratch + 0x2000;
            memcpy(memory.host(code), kCode, sizeof kCode);
            noteCodeCopiedOutOfAnImage(code, sizeof kCode);
            const uint32_t functions[7] = {code,         code + 0x38,  code + 0x8c, code + 0xc0,
                                           code + 0x104, code + 0x13c, code + 0x1a8};
            Interpreter probe(img, memory, loader);
            // Each run once where nothing of the bridge's is asked of it: code
            // written here is lowered as it is first arrived at from here.
            memory.write<uint32_t>(cells, scratch + 0x3000);
            memory.write<uint32_t>(cells + 4, functions[4]);
            for (const uint32_t f : functions) {
                probe.cpu().sp() = scratch + 0x1e00;
                if (probe.callPointer(f, {scratch, scratch}, 1000) != StopReason::Returned) {
                    printf("  the callback at 0x%x did not run\n", f);
                    return 1;
                }
            }
            memory.write<uint32_t>(log, 0);
            memory.write<uint32_t>(cells + 4, loader.trapForSymbol("_objc_msgSend"));
            memory.write<uint32_t>(cells + 8, bridge.guestSelector("probeText"));
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                const uint32_t sp = scratch + 0x800;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  nothing answers %s\n", sym);
                    return 0;
                }
                return probe.cpu().r[0];
            };
            return ios32ContainersProbe(bridge, memory, scratch + 0x4000, log, functions, call);
        }
