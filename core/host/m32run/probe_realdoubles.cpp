// Part of core/host/m32run.cpp: main's probe --realdoubles.
        if (do_realdoubles) {
            hdr("a time interval answered in two registers");
            // A method's encoding says `d` for an NSTimeInterval and for a
            // CGFloat alike, and the guest reads the first from r0 and r1 and
            // the second from r0 alone. Which it is is settled by the
            // selector's name, from the list tools/generate_double_selectors.py
            // reads out of the SDK's headers. A class is made here with
            // methods under GLKit's and CoreMotion's names, each answering a
            // double, and one under a CGFloat's name; each is sent as a guest
            // sends it, and what came back in the two registers is said. A
            // setter under a CoreMotion name is handed a double in r2 and r3
            // and says what arrived.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0500000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            const uint32_t plain =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (plain == UINT32_MAX) {
                printf("  this image imports no objc_msgSend\n");
                return 1;
            }
            static double arrived = 0;
            using Imp = void (*)(void);
            Class cls = objc_allocateClassPair(objc_getClass("NSObject"),
                                               "Ios32ProbeRealDoubles", 0);
            auto add = [&](const char* name, Imp imp, const char* enc) {
                class_addMethod(cls, sel_registerName(name), reinterpret_cast<IMP>(imp), enc);
            };
            // 0.25 is 0x3fd0000000000000 as a double and 0x3e800000 as a
            // float, so the registers say which was handed back.
            const char* const quarter[] = {"timeSinceLastUpdate", "timeSinceLastDraw",
                                           "timeSinceFirstResume", "timeSinceLastResume",
                                           "accelerometerUpdateInterval",
                                           "deviceMotionUpdateInterval", "roll", "yaw",
                                           "contentScaleFactor"};
            for (const char* name : quarter) {
                add(name, reinterpret_cast<Imp>(+[](void*, SEL) -> double { return 0.25; }),
                    "d16@0:8");
            }
            add("setAccelerometerUpdateInterval:",
                reinterpret_cast<Imp>(+[](void*, SEL, double v) { arrived = v; }), "v24@0:8d16");
            objc_registerClassPair(cls);
            using Make = void* (*)(void*, SEL);
            const uint32_t obj = bridge.handleFor(reinterpret_cast<Make>(objc_msgSend)(
                reinterpret_cast<Make>(objc_msgSend)((void*)cls, sel_registerName("alloc")),
                sel_registerName("init")));
            const uint32_t back = scratch + 0x2000;
            auto send = [&](const char* sel, uint32_t r2, uint32_t r3) {
                probe.cpu().r[0] = obj;
                probe.cpu().r[1] = bridge.guestSelector(sel);
                probe.cpu().r[2] = r2;
                probe.cpu().r[3] = r3;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                BridgeResult br = bridge.dispatch(probe, plain);
                return br.handled && probe.cpu().pc() == back;
            };
            for (const char* name : quarter) {
                // r1 is the selector on the way in; a float's answer leaves
                // it, so only r0 is said for one.
                if (!send(name, 0, 0)) {
                    printf("  %-28s declined\n", name);
                    continue;
                }
                const uint32_t r0 = probe.cpu().r[0], r1 = probe.cpu().r[1];
                if (r0 == 0 && r1 == 0x3fd00000u)
                    printf("  %-28s a double: r0 %08x r1 %08x\n", name, r0, r1);
                else if (r0 == 0x3e800000u)
                    printf("  %-28s a float: r0 %08x\n", name, r0);
                else
                    printf("  %-28s neither: r0 %08x r1 %08x\n", name, r0, r1);
            }
            {
                // 1/64 s, as the pair of words a guest passes for a double.
                const double v = 0.015625;
                uint64_t bits;
                memcpy(&bits, &v, 8);
                arrived = 0;
                const bool ok = send("setAccelerometerUpdateInterval:",
                                     static_cast<uint32_t>(bits),
                                     static_cast<uint32_t>(bits >> 32));
                printf("  %-28s %s%.9g\n", "an interval set", ok ? "" : "declined ", arrived);
            }
            return 0;
        }
