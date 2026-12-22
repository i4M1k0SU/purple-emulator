// Part of core/host/m32run.cpp: main's probe --fpanswers.
        if (do_fpanswers) {
            // The floats a framework answers a guest with, under FPSCR as a
            // thread starts ("launch": FZ and DN) and with both clear
            // ("FZ0DN0"), sent and called as a guest sends and calls: through
            // the objc_msgSend and objc_msgSend_stret traps and through the
            // generated bridges. Each line is a name, a tab and what the
            // bridge answered, as bits; the check holds it to what an iPhone 5
            // on iOS 9.0.2 answered (tools/devprobe's libc_numbers.m and
            // libc_math.m) and, where the device was not asked, to the rule
            // the bridge keeps. See frameworkAnswer in fp_mode.h and
            // check_framework_floats_answer_as_ios_9_left_them.
            hdr("frameworks' floats under the caller's FZ, as iOS 9 left them");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0100000u, span = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 0x400;
            const uint32_t back = scratch + 0x40;
            const uint32_t heap = scratch + 0x100;
            constexpr uint32_t kLaunch = 0x03000000u, kPlain = 0;
            auto line = [&](const std::string& name, const std::string& value) {
                printf("  %s\t%s\n", name.c_str(), value.c_str());
            };
            auto hex32 = [](uint32_t v) {
                char b[16];
                snprintf(b, sizeof b, "0x%08x", v);
                return std::string(b);
            };
            auto hex64 = [](uint32_t lo, uint32_t hi) {
                char b[24];
                snprintf(b, sizeof b, "0x%08x%08x", hi, lo);
                return std::string(b);
            };
            auto bits = [](float f) {
                uint32_t b;
                memcpy(&b, &f, 4);
                return b;
            };
            auto words = [](double d, uint32_t& lo, uint32_t& hi) {
                uint64_t b;
                memcpy(&b, &d, 8);
                lo = static_cast<uint32_t>(b);
                hi = static_cast<uint32_t>(b >> 32);
            };
            auto poison = [&] {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = stack_top;
            };
            auto place = [&](std::initializer_list<uint32_t> regs) {
                uint32_t i = 0;
                for (uint32_t v : regs) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(stack_top + (i - 4) * 4, v);
                    ++i;
                }
            };
            // A generated bridge, as dispatch calls one.
            auto gen = [&](const char* sym, std::initializer_list<uint32_t> regs) -> uint32_t {
                ios32::gen::Handler fn = ios32::gen::lookup(sym);
                if (!fn) {
                    line(sym, "NOT IN THE TABLE");
                    return 0xDEADBEEFu;
                }
                poison();
                place(regs);
                probe.cpu().lr() = 0;
                ios32::gen::Frame f(probe, memory, bridge);
                f.named(sym);
                fn(f);
                return probe.cpu().r[0];
            };
            // A send through the guest's own trap, objc_msgSend or
            // objc_msgSend_stret, with the words after _cmd.
            auto trapIndex = [&](const char* sym) {
                const uint32_t trap = loader.trapForSymbol(sym);
                return trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
            };
            const uint32_t send_idx = trapIndex("_objc_msgSend");
            const uint32_t stret_idx = trapIndex("_objc_msgSend_stret");
            auto dispatched = [&](uint32_t idx) {
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                return idx != UINT32_MAX && bridge.dispatch(probe, idx).handled &&
                       probe.cpu().pc() == back;
            };
            auto send = [&](uint32_t receiver, const char* sel, std::initializer_list<uint32_t> after) {
                poison();
                std::vector<uint32_t> regs = {receiver, bridge.guestSelector(sel)};
                regs.insert(regs.end(), after.begin(), after.end());
                uint32_t i = 0;
                for (uint32_t v : regs) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(stack_top + (i - 4) * 4, v);
                    ++i;
                }
                return dispatched(send_idx);
            };
            // Into a buffer fenced with 0xA5, `n` words of it the answer's.
            const uint32_t out = heap + 0x800;
            auto stret = [&](uint32_t receiver, const char* sel, std::initializer_list<uint32_t> after,
                             uint32_t n) {
                memset(memory.host(out - 4), 0xA5, n * 4 + 8);
                poison();
                std::vector<uint32_t> regs = {out, receiver, bridge.guestSelector(sel)};
                regs.insert(regs.end(), after.begin(), after.end());
                uint32_t i = 0;
                for (uint32_t v : regs) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(stack_top + (i - 4) * 4, v);
                    ++i;
                }
                if (!dispatched(stret_idx)) return std::string("declined");
                std::string s;
                for (uint32_t k = 0; k <= n + 1; ++k) {
                    if (!s.empty()) s += " ";
                    s += hex32(memory.read<uint32_t>(out - 4 + 4 * k));
                }
                return s;
            };
            // UFC as the thread's FPSR has it after the call, raised since it
            // was cleared before.
            auto ufc = [&] { return (guestFpscr(probe.cpu()) & kFpscrUnderflow) ? " UFC" : " no UFC"; };
            auto modes = {std::make_pair(std::string(""), kLaunch), std::make_pair(std::string(".FZ0DN0"), kPlain)};

            // ---- -floatValue, -doubleValue and CFStringGetDoubleValue of a
            // number whose float or double is a denormal: the device's
            // libc.numbers.NSString:* lines, under launch. FZ0DN0 is the
            // host's own answer, kept: the device was asked under launch only.
            for (const char* in : {"1.5e-45", "1e-310", "-1e-310"}) {
                CFStringRef text = CFStringCreateWithCString(nullptr, in, kCFStringEncodingUTF8);
                const uint32_t h = bridge.handleFor((void*)text);
                for (const auto& [suffix, mode] : modes) {
                    probe.cpu().fpscr = mode;
                    const std::string f = send(h, "floatValue", {}) ? hex32(probe.cpu().r[0]) : "declined";
                    const std::string d = send(h, "doubleValue", {}) ? hex64(probe.cpu().r[0], probe.cpu().r[1])
                                                                      : "declined";
                    const uint32_t lo = gen("_CFStringGetDoubleValue", {h});
                    line(std::string("numbers.NSString:") + in + suffix,
                         "floatValue " + f + " doubleValue " + d + " CFStringGetDoubleValue " +
                             hex64(lo, probe.cpu().r[1]));
                }
                CFRelease(text);
            }

            // ---- The flag. A denormal handed back as it was stored, with no
            // arithmetic of the host's to raise anything: UFC is the
            // bridge's, as VFP's flush of a result raised it.
            {
                using NumberWithDouble = void* (*)(void*, SEL, double);
                void* number = reinterpret_cast<NumberWithDouble>(objc_msgSend)(
                    (void*)objc_getClass("NSNumber"), sel_registerName("numberWithDouble:"), 5e-324);
                const uint32_t h = bridge.handleFor(number);
                for (const auto& [suffix, mode] : modes) {
                    probe.cpu().fpscr = mode;
                    clearGuestFlags();
                    const bool ok = send(h, "doubleValue", {});
                    line("NSNumber:5e-324.doubleValue" + suffix,
                         ok ? hex64(probe.cpu().r[0], probe.cpu().r[1]) + ufc() : std::string("declined"));
                }
            }

            // ---- A struct answered by value: a CGPoint whose x the host made
            // a float denormal. -pointValue goes the plain struct path,
            // -transformPoint: (an argument) the libffi one; both the
            // NSInvocation path under IOS32_NOPLAINSTRUCT.
            {
                using ValueWithPoint = void* (*)(void*, SEL, CGPoint);
                void* value = reinterpret_cast<ValueWithPoint>(objc_msgSend)(
                    (void*)objc_getClass("NSValue"), sel_registerName("valueWithPoint:"), CGPointMake(1e-40, 1));
                using Make = void* (*)(void*, SEL);
                using ScaleBy = void (*)(void*, SEL, double);
                void* t = reinterpret_cast<Make>(objc_msgSend)((void*)objc_getClass("NSAffineTransform"),
                                                               sel_registerName("transform"));
                reinterpret_cast<ScaleBy>(objc_msgSend)(t, sel_registerName("scaleBy:"), 1e-20);
                const uint32_t hv = bridge.handleFor(value), ht = bridge.handleFor(t);
                for (const auto& [suffix, mode] : modes) {
                    probe.cpu().fpscr = mode;
                    line("NSValue.pointValue:1e-40,1" + suffix, stret(hv, "pointValue", {}, 2));
                    line("NSAffineTransform.transformPoint:1e-20,1e-20" + suffix,
                         stret(ht, "transformPoint:", {bits(1e-20f), bits(1e-20f)}, 2));
                }
            }

            // ---- The generated bridges: a float (Accelerate's), a CGFloat
            // (a colour's alpha, handed back as it was stored) and the
            // CGFloats of a struct (CoreGraphics' -- only under launch, where
            // its NEON flushed too).
            {
                const uint32_t x = heap, y = heap + 16;
                memory.write<uint32_t>(x, bits(1e-20f));
                memory.write<uint32_t>(y, bits(1e-20f));
                for (const auto& [suffix, mode] : modes) {
                    probe.cpu().fpscr = mode;
                    line("cblas_sdot:1e-20,1e-20" + suffix, hex32(gen("_cblas_sdot", {1, x, 1, y, 1})));
                    probe.cpu().fpscr = kPlain;
                    const uint32_t colour = gen("_CGColorCreateGenericGray", {bits(0.5f), bits(1e-40f)});
                    probe.cpu().fpscr = mode;
                    line("CGColorGetAlpha:1e-40" + suffix, hex32(gen("_CGColorGetAlpha", {colour})));
                }
                probe.cpu().fpscr = kLaunch;
                memset(memory.host(out - 4), 0xA5, 16);
                gen("_CGPointApplyAffineTransform",
                    {out, bits(1e-20f), bits(1e-20f), bits(1e-20f), 0, 0, bits(1e-20f), 0, 0});
                line("CGPointApplyAffineTransform:1e-20,1e-20,scale1e-20",
                     hex32(memory.read<uint32_t>(out - 4)) + " " + hex32(memory.read<uint32_t>(out)) + " " +
                         hex32(memory.read<uint32_t>(out + 4)) + " " + hex32(memory.read<uint32_t>(out + 8)));
            }

            // ---- libm's, which the generated bridges call too and which
            // keep a denormal under FZ where the device's did:
            // libc.math.<fn>.launch, the inputs' [2] and [3] (the least
            // denormal and the greatest) and the pairs' [16].
            probe.cpu().fpscr = kLaunch;
            for (const char* fn : {"asinh", "atanh", "expm1"}) {
                std::string v;
                for (uint64_t in : {0x0000000000000001ull, 0x000fffffffffffffull}) {
                    const uint32_t lo = gen((std::string("_") + fn).c_str(),
                                            {static_cast<uint32_t>(in), static_cast<uint32_t>(in >> 32)});
                    v += (v.empty() ? "" : " ") + hex64(lo, probe.cpu().r[1]);
                }
                line(std::string("math.") + fn + ".launch", v);
            }
            for (const char* fn : {"expm1f", "log1pf", "sinhf"}) {
                std::string v;
                for (uint32_t in : {0x00000001u, 0x007fffffu}) {
                    v += (v.empty() ? "" : " ") + hex32(gen((std::string("_") + fn).c_str(), {in}));
                }
                line(std::string("math.") + fn + ".launch", v);
            }
            for (const char* fn : {"nextafter", "remainder"}) {
                uint32_t hlo, hhi;
                words(0.5, hlo, hhi);
                const uint32_t lo = gen((std::string("_") + fn).c_str(), {1, 0, hlo, hhi});
                line(std::string("math.") + fn + ".launch", hex64(lo, probe.cpu().r[1]));
            }
            return 0;
        }
