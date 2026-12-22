// Part of core/host/m32run.cpp: main's probe --dladdr.
        if (do_dladdr) {
            hdr("dladdr of an address that stands for a framework's code");
            // An IMP the guest asks the runtime for is, for a framework's
            // method, a trap: the guest can branch to it and nothing else.
            // An imported C function's address is a trap too. On a device
            // both are addresses inside a framework, and dladdr says which
            // one and which symbol -- a crash reporter names frames that
            // way, and an SDK of the era looks at where -[NSFileManager
            // fileExistsAtPath:] lives before it trusts the answer. dladdr
            // answered 0 and wrote nothing, and the caller read a file name
            // out of whatever its stack held.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0790000u, span = 0x4000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(scratch), 0, span);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = scratch + 0x3000;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  %-40s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto cstring = [&](uint32_t at) -> std::string {
                std::string out;
                for (; at && memory.regionEnd(at) > at && out.size() < 512; ++at) {
                    const char c = static_cast<char>(memory.read<uint8_t>(at));
                    if (!c) break;
                    out.push_back(c);
                }
                return out;
            };
            const uint32_t info = scratch + 0x100;
            auto ask = [&](const char* what, uint32_t addr) {
                // What the caller's stack held, so that "wrote nothing" shows.
                for (uint32_t i = 0; i < 16; i += 4) memory.write<uint32_t>(info + i, 0);
                const uint32_t rc = call("_dladdr", {addr, info});
                const uint32_t fbase = memory.read<uint32_t>(info + 4);
                printf("  %s: %u, dli_fname \"%s\", dli_sname \"%s\", dli_saddr %s, "
                       "dli_fbase %s\n",
                       what, rc, cstring(memory.read<uint32_t>(info)).c_str(),
                       cstring(memory.read<uint32_t>(info + 8)).c_str(),
                       memory.read<uint32_t>(info + 12) == addr ? "the address" : "another",
                       fbase && memory.regionEnd(fbase) >= uint64_t(fbase) + 28 &&
                               memory.read<uint32_t>(fbase) == 0xFEEDFACEu
                           ? "a mach_header" : "nothing");
                return fbase;
            };
            const uint32_t fm = bridge.handleFor((void*)objc_getClass("NSFileManager"));
            const uint32_t imp = call("_class_getMethodImplementation",
                                      {fm, bridge.guestSelector("fileExistsAtPath:")});
            printf("  the IMP is a trap: %s\n", Loader::isTrap(imp) ? "yes" : "no");
            const uint32_t base1 = ask("the IMP of -[NSFileManager fileExistsAtPath:]", imp);
            const uint32_t str = bridge.handleFor((void*)objc_getClass("NSString"));
            const uint32_t imp2 = call("_class_getMethodImplementation",
                                       {str, bridge.guestSelector("lastPathComponent")});
            const uint32_t base2 = ask("the IMP of -[NSString lastPathComponent]", imp2);
            printf("  one framework, one header: %s\n",
                   base1 && base1 == base2 ? "yes" : "no");
            // And a C function the guest imports, by the library its own
            // binary bound the name to.
            uint32_t fn = 0;
            for (const auto& i : loader.imports())
                if (i.symbol == "_NSLog" && !i.sites.empty()) fn = i.trap_addr;
            if (fn) ask("the address of NSLog", fn);
            else printf("  this app does not import NSLog\n");
            // An address that is nothing is still nothing.
            ask("an address in no image", 0x00000010u);
            // The spelling: a Mac's framework is versioned, a simulator's is
            // under its runtime root, and a device has neither.
            printf("  a Mac's path: %s\n",
                   ObjCBridge::eraImagePath("/System/Library/Frameworks/Foundation.framework/"
                                            "Versions/C/Foundation").c_str());
            printf("  a simulator runtime's path: %s\n",
                   ObjCBridge::eraImagePath(
                       "/Library/Developer/CoreSimulator/Volumes/iOS_23A/Library/Developer/"
                       "CoreSimulator/Profiles/Runtimes/iOS.simruntime/Contents/Resources/"
                       "RuntimeRoot/System/Library/Frameworks/UIKit.framework/UIKit").c_str());
            printf("  a library's path: %s\n",
                   ObjCBridge::eraImagePath("/usr/lib/libobjc.A.dylib").c_str());
            printf("  a path of no system image: \"%s\"\n",
                   ObjCBridge::eraImagePath("/Users/somebody/build/m32run").c_str());
            return 0;
        }
