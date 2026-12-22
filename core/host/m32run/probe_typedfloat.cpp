// Part of core/host/m32run.cpp: main's probe --typedfloat.
        if (do_typedfloat) {
            hdr("floats, doubles and geometry sent to a framework's method");
            // A send with a float, a double or a struct in it went through
            // NSInvocation whatever else it carried. One whose arguments and
            // return are all of kinds the libffi path widens and narrows
            // already -- objects, selectors, integers, floats, doubles, a
            // struct of CGFloats, an NSRange -- goes that way instead
            // (ObjCBridge::sendIsTyped). A class is made here with a method
            // of each shape; each is sent as a guest sends it, with the
            // guest's words in its registers and on its stack, and says the
            // bits that arrived and the bits that came back.
            //
            // Everything down to the count of sends is the same text with
            // IOS32_TYPED_FLOAT_SENDS=0 in the environment, where every one
            // of them is an NSInvocation: that is the comparison. The counts
            // after it say which way the sends went, and the last part what
            // one costs.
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
            const uint32_t stret =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend_stret"));
            if (plain == UINT32_MAX || stret == UINT32_MAX) {
                printf("  this image imports no objc_msgSend or no objc_msgSend_stret\n");
                return 1;
            }

            struct D2 { double v[2]; };
            struct D4 { double v[4]; };
            struct D6 { double v[6]; };
            struct D16 { double v[16]; };
            struct Q2 { uint64_t v[2]; };
            // What the last method run was handed, as bits, and how often
            // one has run.
            struct Got {
                uint64_t w[24];
                int n;
                int ran;
                void word(uint64_t v) { if (n < 24) w[n++] = v; }
                void real(double d) {
                    uint64_t b;
                    memcpy(&b, &d, 8);
                    word(b);
                }
                void single(float f) {
                    uint32_t b;
                    memcpy(&b, &f, 4);
                    word(b);
                }
            };
            static Got got;
            // The objects a method is handed, to be said as which one arrived
            // and not as an address.
            static void* friends[4] = {};
            auto who = +[](void* p) -> uint64_t {
                if (!p) return 0;
                for (uint64_t i = 0; i < 4; ++i)
                    if (friends[i] == p) return 0xF0 + i;
                return 0xBAD;
            };
            static uint64_t (*which)(void*) = nullptr;
            which = who;

            using Imp = void (*)(void);
            Class cls = objc_allocateClassPair(objc_getClass("NSObject"),
                                               "Ios32ProbeTypedFloat", 0);
            auto add = [&](Class c, const char* name, Imp imp, const char* enc) {
                class_addMethod(c, sel_registerName(name), reinterpret_cast<IMP>(imp), enc);
            };
            // -- CGFloats, alone.
            add(cls, "setProbeAlpha:", reinterpret_cast<Imp>(+[](void*, SEL, double a) {
                    ++got.ran;
                    got.real(a);
                }), "v24@0:8d16");
            add(cls, "probeAlpha", reinterpret_cast<Imp>(+[](void*, SEL) -> double {
                    ++got.ran;
                    return 0.7;
                }), "d16@0:8");
            add(cls, "probeScaled:by:", reinterpret_cast<Imp>(+[](void*, SEL, double a,
                                                                 double b) -> double {
                    ++got.ran;
                    got.real(a);
                    got.real(b);
                    return a * b;
                }), "d32@0:8d16d24");
            // -- real doubles, under names the SDK's headers give one.
            add(cls, "timeIntervalSinceNow", reinterpret_cast<Imp>(+[](void*, SEL) -> double {
                    ++got.ran;
                    return -1234.56789;
                }), "d16@0:8");
            add(cls, "timeIntervalSinceDate:", reinterpret_cast<Imp>(+[](void*, SEL,
                                                                        void* date) -> double {
                    ++got.ran;
                    got.word(which(date));
                    return 86400.125;
                }), "d24@0:8@16");
            add(cls, "dateByAddingTimeInterval:", reinterpret_cast<Imp>(+[](void* self, SEL,
                                                                           double t) -> void* {
                    ++got.ran;
                    got.real(t);
                    return self;
                }), "@24@0:8d16");
            // An object in r2, so the double is r3 and the first stack word.
            add(cls, "goalToInterceptAgent:maxPredictionTime:",
                reinterpret_cast<Imp>(+[](void*, SEL, void* agent, double t) -> void* {
                    ++got.ran;
                    got.word(which(agent));
                    got.real(t);
                    return friends[1];
                }), "@32@0:8@16d24");
            // -- a float that is one on both sides.
            add(cls, "probeFloat:", reinterpret_cast<Imp>(+[](void*, SEL, float f) -> float {
                    ++got.ran;
                    got.single(f);
                    return f * 0.5f;
                }), "f20@0:8f16");
            // -- structs of CGFloats, in and out.
            add(cls, "setProbeCenter:", reinterpret_cast<Imp>(+[](void*, SEL, D2 p) {
                    ++got.ran;
                    for (double d : p.v) got.real(d);
                }), "v32@0:8{CGPoint=dd}16");
            add(cls, "setProbeFrame:", reinterpret_cast<Imp>(+[](void*, SEL, D4 r) {
                    ++got.ran;
                    for (double d : r.v) got.real(d);
                }), "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16");
            add(cls, "probePoint:toView:", reinterpret_cast<Imp>(+[](void*, SEL, D2 p,
                                                                    void* view) -> D2 {
                    ++got.ran;
                    for (double d : p.v) got.real(d);
                    got.word(which(view));
                    return {{p.v[0] + 0.25, p.v[1] - 0.25}};
                }), "{CGPoint=dd}40@0:8{CGPoint=dd}16@32");
            add(cls, "probeRect:insetBy:", reinterpret_cast<Imp>(+[](void*, SEL, D4 r,
                                                                    D4 in) -> D4 {
                    ++got.ran;
                    for (double d : r.v) got.real(d);
                    for (double d : in.v) got.real(d);
                    return {{r.v[0] + in.v[1], r.v[1] + in.v[0],
                             r.v[2] - in.v[1] - in.v[3], r.v[3] - in.v[0] - in.v[2]}};
                }), "{CGRect={CGPoint=dd}{CGSize=dd}}80@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16"
                    "{UIEdgeInsets=dddd}48");
            add(cls, "probeSizeThatFits:", reinterpret_cast<Imp>(+[](void*, SEL, D2 s) -> D2 {
                    ++got.ran;
                    for (double d : s.v) got.real(d);
                    return {{s.v[0] / 3.0, s.v[1] / 3.0}};
                }), "{CGSize=dd}32@0:8{CGSize=dd}16");
            add(cls, "probeTransform:", reinterpret_cast<Imp>(+[](void*, SEL, D6 t) -> D6 {
                    ++got.ran;
                    for (double d : t.v) got.real(d);
                    return {{t.v[3], t.v[2], t.v[1], t.v[0], t.v[5] + 0.5, t.v[4] + 0.5}};
                }), "{CGAffineTransform=dddddd}64@0:8{CGAffineTransform=dddddd}16");
            add(cls, "probeTransform3D:", reinterpret_cast<Imp>(+[](void*, SEL, D16 t) -> D16 {
                    ++got.ran;
                    D16 back{};
                    for (int i = 0; i < 16; ++i) {
                        got.real(t.v[i]);
                        back.v[15 - i] = t.v[i] * 2.0;
                    }
                    return back;
                }), "{CATransform3D=dddddddddddddddd}144@0:8{CATransform3D=dddddddddddddddd}16");
            // -- an NSRange, in and out, and beside an object.
            add(cls, "probeRange:", reinterpret_cast<Imp>(+[](void*, SEL, Q2 r) -> Q2 {
                    ++got.ran;
                    got.word(r.v[0]);
                    got.word(r.v[1]);
                    return {{r.v[0] + r.v[1], 0x7FFFFFFFFFFFFFFFull}};
                }), "{_NSRange=QQ}32@0:8{_NSRange=QQ}16");
            add(cls, "probeIndexOf:inRange:", reinterpret_cast<Imp>(+[](void*, SEL, void* o,
                                                                       Q2 r) -> uint64_t {
                    ++got.ran;
                    got.word(which(o));
                    got.word(r.v[0]);
                    got.word(r.v[1]);
                    return r.v[0] + 1;
                }), "Q40@0:8@16{_NSRange=QQ}24");
            // -- integers of each width beside a CGFloat.
            add(cls, "probeChar:uchar:short:int:integer:flag:scale:",
                reinterpret_cast<Imp>(+[](void*, SEL, signed char c, unsigned char u, short s,
                                          int i, long q, bool b, double d) -> int {
                    ++got.ran;
                    got.word(static_cast<uint64_t>(static_cast<int64_t>(c)));
                    got.word(u);
                    got.word(static_cast<uint64_t>(static_cast<int64_t>(s)));
                    got.word(static_cast<uint64_t>(static_cast<int64_t>(i)));
                    got.word(static_cast<uint64_t>(q));
                    got.word(b ? 1 : 0);
                    got.real(d);
                    return -42;
                }), "i52@0:8c16C20s24i28q32B40d44");
            add(cls, "probeIsPositive:", reinterpret_cast<Imp>(+[](void*, SEL, double d) -> bool {
                    ++got.ran;
                    got.real(d);
                    return d > 0;
                }), "B24@0:8d16");
            // -- a class and a selector beside a CGFloat.
            add(cls, "probeClass:selector:weight:",
                reinterpret_cast<Imp>(+[](void*, SEL, void* c, SEL s, double w) -> void* {
                    ++got.ran;
                    got.word(c == (void*)objc_getClass("NSString") ? 0xC1A55 : 0xBAD);
                    got.word(s == sel_registerName("probeAlpha") ? 0x5E1 : 0xBAD);
                    got.real(w);
                    return c;
                }), "#40@0:8#16:24d32");
            // -- a method that raises, which is the same failed send.
            add(cls, "probeRaise:", reinterpret_cast<Imp>(+[](void*, SEL, double) {
                    ++got.ran;
                    using Make = void* (*)(void*, SEL, CFStringRef, CFStringRef, void*);
                    void* e = reinterpret_cast<Make>(objc_msgSend)(
                        (void*)objc_getClass("NSException"),
                        sel_registerName("exceptionWithName:reason:userInfo:"),
                        CFSTR("Ios32ProbeRaise"), CFSTR("the probe's method raised"),
                        nullptr);
                    objc_exception_throw((id)e);
                }), "v24@0:8d16");
            // -- and on the class itself.
            add(object_getClass((id)cls), "probeScreenScale:",
                reinterpret_cast<Imp>(+[](void*, SEL, double s) -> double {
                    ++got.ran;
                    got.real(s);
                    return s * 2.0;
                }), "d24@0:8d16");
            // -- the two answers the ways give differently; see below.
            add(cls, "probeSmall:", reinterpret_cast<Imp>(+[](void*, SEL, double) -> signed char {
                    ++got.ran;
                    return -3;
                }), "c24@0:8d16");
            add(cls, "probeMissing:", reinterpret_cast<Imp>(+[](void*, SEL, Q2) -> uint64_t {
                    ++got.ran;
                    return 0x7FFFFFFFFFFFFFFFull;
                }), "Q32@0:8{_NSRange=QQ}16");
            // -- what stays an NSInvocation's.
            add(cls, "probeFill:scale:", reinterpret_cast<Imp>(+[](void*, SEL, float* out,
                                                                  double s) {
                    ++got.ran;
                    got.real(s);
                    if (out) *out = static_cast<float>(s) * 4.0f;
                }), "v32@0:8^f16d24");
            add(cls, "probeLong:scale:", reinterpret_cast<Imp>(+[](void*, SEL, double d,
                                                                  double s) {
                    ++got.ran;
                    got.real(d);
                    got.real(s);
                }), "v32@0:8D16d24");
            add(cls, "initWithProbeScale:", reinterpret_cast<Imp>(+[](void* self, SEL,
                                                                     double s) -> void* {
                    ++got.ran;
                    got.real(s);
                    return self;
                }), "@24@0:8d16");
            add(cls, "sleepForTimeInterval:", reinterpret_cast<Imp>(+[](void*, SEL, double s) {
                    ++got.ran;
                    got.real(s);
                }), "v24@0:8d16");
            add(cls, "probeCoordinate:", reinterpret_cast<Imp>(+[](void*, SEL, D2 c) {
                    ++got.ran;
                    for (double d : c.v) got.real(d);
                }), "v32@0:8{CLLocationCoordinate2D=dd}16");
            // -- three under signatures nothing else here is spelled with,
            // for how often a call is laid out; see below.
            add(cls, "probeLaidOut:count:step:total:",
                reinterpret_cast<Imp>(+[](void*, SEL, double a, int, double, long) -> double {
                    ++got.ran;
                    return a;
                }), "d44@0:8d16i24d28q36");
            add(cls, "probeLaidOutAgain:count:step:total:",
                reinterpret_cast<Imp>(+[](void*, SEL, double a, int, double, long) -> double {
                    ++got.ran;
                    return a + 1.0;
                }), "d44@0:8d16i24d28q36");
            add(cls, "probeCounted:small:wide:",
                reinterpret_cast<Imp>(+[](void*, SEL, int a, unsigned short, int) -> int {
                    ++got.ran;
                    return a;
                }), "i28@0:8i16S20i24");
            // And one that marshals nothing, for what a send costs before it.
            add(cls, "probeSelf", reinterpret_cast<Imp>(+[](void* self, SEL) -> void* {
                    ++got.ran;
                    return self;
                }), "@16@0:8");
            objc_registerClassPair(cls);

            using Make = void* (*)(void*, SEL);
            auto made = [&](Class c) {
                return reinterpret_cast<Make>(objc_msgSend)(
                    reinterpret_cast<Make>(objc_msgSend)((void*)c, sel_registerName("alloc")),
                    sel_registerName("init"));
            };
            void* const self_host = made(cls);
            friends[0] = self_host;
            friends[1] = made(objc_getClass("NSObject"));
            friends[2] = (void*)cls;
            const uint32_t obj = bridge.handleFor(self_host);
            const uint32_t other = bridge.handleFor(friends[1]);
            const uint32_t cls_handle = bridge.handleFor((void*)cls);

            const uint32_t ret = scratch + 0x400;
            const uint32_t back = scratch + 0x2000;  // where the guest would go on
            const uint32_t sp = scratch + 0x7000;
            auto bits = [](float f) {
                uint32_t b;
                memcpy(&b, &f, 4);
                return b;
            };
            auto lo = [](double d) {
                uint64_t b;
                memcpy(&b, &d, 8);
                return static_cast<uint32_t>(b);
            };
            auto hi = [](double d) {
                uint64_t b;
                memcpy(&b, &d, 8);
                return static_cast<uint32_t>(b >> 32);
            };
            // One send as guest code makes it: the receiver and the selector
            // in the first registers -- behind the buffer for a struct -- and
            // the words after them in what registers are left and then on
            // the stack.
            auto send = [&](bool to_buffer, uint32_t receiver, const char* sel,
                            const std::vector<uint32_t>& words, std::string* why) {
                CpuState& cpu = probe.cpu();
                uint32_t reg = 0;
                if (to_buffer) cpu.r[reg++] = ret;
                cpu.r[reg++] = receiver;
                cpu.r[reg++] = bridge.guestSelector(sel);
                for (uint32_t r = reg; r < 4; ++r) cpu.r[r] = 0;
                uint32_t at = sp;
                memset(memory.host(sp), 0, 256);
                for (uint32_t w : words) {
                    if (reg < 4) {
                        cpu.r[reg++] = w;
                    } else {
                        memory.write<uint32_t>(at, w);
                        at += 4;
                    }
                }
                cpu.sp() = sp;
                cpu.lr() = back;
                cpu.pc() = 0;
                BridgeResult br = bridge.dispatch(probe, to_buffer ? stret : plain);
                if (why) *why = br.handled ? "" : br.error;
                return br.handled;
            };
            // What a send was handed and what it answered. `answer` says how
            // the answer is read: 'v' nothing, 'w' r0, 'p' r0 and r1, 'o' an
            // object said as which one, and a number the bytes of a struct.
            int sends_made = 0;
            auto asked = [&](const char* what, uint32_t receiver, const char* sel,
                             const std::vector<uint32_t>& words, char answer,
                             uint32_t bytes = 0) {
                memset(memory.host(ret - 16), 0xEE, 192);
                got = Got{};
                ++sends_made;
                std::string why;
                const bool to_buffer = answer == 's';
                const bool handled = send(to_buffer, receiver, sel, words, &why);
                std::string out = "arrived";
                char buf[64];
                for (int i = 0; i < got.n; ++i) {
                    snprintf(buf, sizeof buf, " %llx", static_cast<unsigned long long>(got.w[i]));
                    out += buf;
                }
                if (!got.n) out += " nothing";
                out += "; ";
                CpuState& cpu = probe.cpu();
                if (!handled) {
                    out += "declined: " + why;
                } else if (answer == 'v') {
                    out += "answered nothing";
                } else if (answer == 'w') {
                    snprintf(buf, sizeof buf, "answered r0 %08x", cpu.r[0]);
                    out += buf;
                } else if (answer == 'p') {
                    snprintf(buf, sizeof buf, "answered r0 %08x r1 %08x", cpu.r[0], cpu.r[1]);
                    out += buf;
                } else if (answer == 'o') {
                    snprintf(buf, sizeof buf, "answered object %llx",
                             static_cast<unsigned long long>(
                                 which(bridge.objectFor(cpu.r[0]))));
                    out += buf;
                } else {
                    out += "answered";
                    for (uint32_t off = 0; off < bytes; off += 4) {
                        snprintf(buf, sizeof buf, " %08x", memory.read<uint32_t>(ret + off));
                        out += buf;
                    }
                    if (cpu.r[0] != ret) out += " +r0 moved";
                }
                if (handled && cpu.pc() != back) out += " +not returned";
                // Nothing before the buffer and nothing past the struct.
                const uint8_t* at = memory.host(ret - 16);
                for (uint32_t i = 0; i < 192; ++i) {
                    if (i >= 16 && i < 16 + bytes) continue;
                    if (at[i] != 0xEE) {
                        out += " +overrun";
                        break;
                    }
                }
                snprintf(buf, sizeof buf, "; ran %d", got.ran);
                out += buf;
                printf("  %-30s %s\n", what, out.c_str());
            };

            const uint64_t before_typed = bridge.invocationSends();
            asked("a CGFloat set", obj, "setProbeAlpha:", {bits(0.3f)}, 'v');
            asked("a CGFloat asked", obj, "probeAlpha", {}, 'w');
            asked("two CGFloats, one back", obj, "probeScaled:by:", {bits(1.5f), bits(-2.25f)},
                  'w');
            asked("an interval asked", obj, "timeIntervalSinceNow", {}, 'p');
            asked("an interval since a date", obj, "timeIntervalSinceDate:", {other}, 'p');
            asked("an interval added", obj, "dateByAddingTimeInterval:",
                  {lo(0.015625), hi(0.015625)}, 'o');
            asked("an interval behind an object", obj, "goalToInterceptAgent:maxPredictionTime:",
                  {other, lo(-7.0e100), hi(-7.0e100)}, 'o');
            asked("a float", obj, "probeFloat:", {bits(3.14159274f)}, 'w');
            asked("a point set", obj, "setProbeCenter:", {bits(160.5f), bits(-240.25f)}, 'v');
            asked("a rectangle set", obj, "setProbeFrame:",
                  {bits(1.5f), bits(2.5f), bits(320.0f), bits(480.0f)}, 'v');
            asked("a point for a point", obj, "probePoint:toView:",
                  {bits(10.5f), bits(20.5f), other}, 's', 8);
            asked("a rectangle inset", obj, "probeRect:insetBy:",
                  {bits(0.0f), bits(0.0f), bits(320.0f), bits(480.0f), bits(20.0f), bits(8.0f),
                   bits(44.0f), bits(8.5f)},
                  's', 16);
            asked("a size for a size", obj, "probeSizeThatFits:", {bits(100.0f), bits(1.0f)}, 's',
                  8);
            asked("an affine transform", obj, "probeTransform:",
                  {bits(1.0f), bits(0.5f), bits(-0.5f), bits(2.0f), bits(160.0f), bits(240.0f)},
                  's', 24);
            {
                std::vector<uint32_t> m;
                for (int i = 0; i < 16; ++i) m.push_back(bits(static_cast<float>(i) + 0.125f));
                asked("a 3D transform", obj, "probeTransform3D:", m, 's', 64);
            }
            asked("a range for a range", obj, "probeRange:", {7, 9}, 's', 8);
            asked("an index within a range", obj, "probeIndexOf:inRange:", {other, 3, 0xFFFFFFF0u},
                  'w');
            asked("integers of each width", obj, "probeChar:uchar:short:int:integer:flag:scale:",
                  {100, 200, 1234, static_cast<uint32_t>(-77777), static_cast<uint32_t>(-5), 1,
                   bits(1.5f)},
                  'w');
            asked("a flag for a CGFloat", obj, "probeIsPositive:", {bits(-0.0f)}, 'w');
            asked("a flag for another", obj, "probeIsPositive:", {bits(1e-30f)}, 'w');
            asked("a class and a selector", obj, "probeClass:selector:weight:",
                  {bridge.handleFor((void*)objc_getClass("NSString")),
                   bridge.guestSelector("probeAlpha"), bits(0.75f)},
                  'w');
            asked("a method that raises", obj, "probeRaise:", {bits(1.0f)}, 'v');
            asked("a CGFloat of the class", cls_handle, "probeScreenScale:", {bits(1.5f)}, 'w');
            asked("a CGFloat set again", obj, "setProbeAlpha:", {bits(1.0f)}, 'v');
            // A Method given another body is read again, not remembered.
            {
                Method m = class_getInstanceMethod(cls, sel_registerName("probeAlpha"));
                const IMP was = method_setImplementation(
                    m, reinterpret_cast<IMP>(reinterpret_cast<Imp>(+[](void*, SEL) -> double {
                        ++got.ran;
                        return 0.125;
                    })));
                asked("a CGFloat of another body", obj, "probeAlpha", {}, 'w');
                method_setImplementation(m, was);
                asked("a CGFloat of the first again", obj, "probeAlpha", {}, 'w');
            }
            const int typed_sends = sends_made;
            const uint64_t typed_invocations = bridge.invocationSends() - before_typed;

            // What is not this path's: a pointer the callee writes through, a
            // long double, an init, the sleep, and a struct of real doubles.
            const uint64_t before_left = bridge.invocationSends();
            sends_made = 0;
            {
                const uint32_t cell = scratch + 0x800;
                memory.write<uint32_t>(cell, 0);
                asked("a float written through", obj, "probeFill:scale:", {cell, bits(0.5f)},
                      'v');
                printf("  %-30s %08x\n", "...and what was written", memory.read<uint32_t>(cell));
            }
            asked("a long double", obj, "probeLong:scale:", {lo(2.5), hi(2.5), bits(3.0f)}, 'v');
            asked("an init with a CGFloat", obj, "initWithProbeScale:", {bits(2.0f)}, 'o');
            asked("a sleep's interval", obj, "sleepForTimeInterval:", {lo(0.5), hi(0.5)}, 'v');
            asked("a coordinate of doubles", obj, "probeCoordinate:",
                  {lo(35.6895), hi(35.6895), lo(139.6917), hi(139.6917)}, 'v');
            const int left_sends = sends_made;
            const uint64_t left_invocations = bridge.invocationSends() - before_left;

            hdr("which way they went");
            printf("  %-30s %d, %llu of them an NSInvocation\n", "sends of the typed shapes",
                   typed_sends, static_cast<unsigned long long>(typed_invocations));
            printf("  %-30s %d, %llu of them an NSInvocation\n", "sends of the shapes left",
                   left_sends, static_cast<unsigned long long>(left_invocations));

            // Three things are not the same both ways, and the libffi path's
            // is what every send without a float in it has always had. A
            // negative char or short the guest passes arrives as that number,
            // extended to the register as this side's callee expects of its
            // caller, where NSInvocation handed over the one or two bytes
            // with nothing above them. A char comes back sign-extended, as
            // the callee of an armv7 call leaves it, where NSInvocation's
            // one byte was zero-extended. And NSNotFound comes back as the
            // guest's own NSNotFound, where the low word of this side's was
            // -1.
            hdr("where the two ways answer differently");
            asked("a negative char and short", obj,
                  "probeChar:uchar:short:int:integer:flag:scale:",
                  {static_cast<uint32_t>(-3), 200, static_cast<uint32_t>(-1234), 7, 9, 0,
                   bits(1.5f)},
                  'w');
            asked("a negative char back", obj, "probeSmall:", {bits(1.0f)}, 'w');
            asked("NSNotFound for a range", obj, "probeMissing:", {0, 4}, 'w');

            // The libffi path read a send's encoding and had the call laid
            // out (ffi_prep_cif) for every send. It is laid out once for a
            // signature and found again by the Method. A thousand sends of a
            // method spelled as nothing else here is; then of a second
            // spelled the same, and of the first given another body, which
            // lay nothing out; and of one with no float in it, which was
            // never an NSInvocation.
            hdr("how often a call is laid out");
            {
                auto thousand = [&](const char* what, const char* sel,
                                    const std::vector<uint32_t>& words) {
                    const uint64_t before = ObjCBridge::sendCifsPrepared();
                    got = Got{};
                    bool all = true;
                    for (int i = 0; i < 1000; ++i) all = send(false, obj, sel, words, nullptr) && all;
                    printf("  %-30s 1000 sends, %s, ran %d: laid out %llu\n", what,
                           all ? "all answered" : "some declined", got.ran,
                           static_cast<unsigned long long>(ObjCBridge::sendCifsPrepared() -
                                                           before));
                };
                const std::vector<uint32_t> mixed = {bits(1.5f), 7, bits(2.5f), 9};
                thousand("a method of floats", "probeLaidOut:count:step:total:", mixed);
                thousand("another spelled the same", "probeLaidOutAgain:count:step:total:",
                         mixed);
                Method m = class_getInstanceMethod(
                    cls, sel_registerName("probeLaidOut:count:step:total:"));
                const IMP was = method_setImplementation(
                    m, method_getImplementation(class_getInstanceMethod(
                           cls, sel_registerName("probeLaidOutAgain:count:step:total:"))));
                thousand("the first with another body", "probeLaidOut:count:step:total:", mixed);
                method_setImplementation(m, was);
                thousand("a method of integers", "probeCounted:small:wide:", {5, 6, 7});
            }

            // What one costs, the best of three rounds: by the clock, and in
            // this process's own time outside the kernel, which leaves out
            // the read of the receiver's isa both ways make and is the one
            // to compare. The first sends are not counted; they fill the
            // caches either way has.
            hdr("what one costs");
            {
                uint32_t iters = 20000;
                if (const char* v = getenv("IOS32_TYPEDFLOAT_ITERS"))
                    iters = static_cast<uint32_t>(strtoul(v, nullptr, 0));
                mach_timebase_info_data_t tb;
                mach_timebase_info(&tb);
                auto user_ns = [] {
                    struct rusage u;
                    getrusage(RUSAGE_SELF, &u);
                    return u.ru_utime.tv_sec * 1e9 + u.ru_utime.tv_usec * 1e3;
                };
                struct Kind {
                    const char* what;
                    bool to_buffer;
                    const char* sel;
                    std::vector<uint32_t> words;
                };
                const Kind kinds[] = {
                    {"nothing marshalled", false, "probeSelf", {}},
                    {"a CGFloat set", false, "setProbeAlpha:", {bits(0.3f)}},
                    {"a CGFloat asked", false, "probeAlpha", {}},
                    {"an interval asked", false, "timeIntervalSinceNow", {}},
                    {"a point set", false, "setProbeCenter:", {bits(160.5f), bits(-240.25f)}},
                    {"a rectangle set", false, "setProbeFrame:",
                     {bits(1.5f), bits(2.5f), bits(320.0f), bits(480.0f)}},
                    {"a point for a point", true, "probePoint:toView:",
                     {bits(10.5f), bits(20.5f), other}},
                    {"a range for a range", true, "probeRange:", {7, 9}},
                };
                for (const Kind& k : kinds) {
                    for (int i = 0; i < 2000; ++i) send(k.to_buffer, obj, k.sel, k.words, nullptr);
                    got = Got{};
                    const uint64_t inv_before = bridge.invocationSends();
                    const uint64_t laid_before = ObjCBridge::sendCifsPrepared();
                    bool all = true;
                    double best = 0, best_user = 0;
                    for (int round = 0; round < 3; ++round) {
                        const double u0 = user_ns();
                        const uint64_t t0 = mach_absolute_time();
                        for (uint32_t i = 0; i < iters; ++i)
                            all = send(k.to_buffer, obj, k.sel, k.words, nullptr) && all;
                        const uint64_t t1 = mach_absolute_time();
                        const double user = (user_ns() - u0) / iters;
                        const double ns =
                            static_cast<double>(t1 - t0) * tb.numer / tb.denom / iters;
                        if (round == 0 || ns < best) best = ns;
                        if (round == 0 || user < best_user) best_user = user;
                    }
                    printf("  %-30s %u sends, three times: %s, ran %d, %llu an NSInvocation, "
                           "%llu laid out; ns a send: %.0f, outside the kernel: %.0f\n",
                           k.what, iters, all ? "all answered" : "some declined", got.ran,
                           static_cast<unsigned long long>(bridge.invocationSends() - inv_before),
                           static_cast<unsigned long long>(ObjCBridge::sendCifsPrepared() -
                                                           laid_before),
                           best, best_user);
                }
            }
            return 0;
        }
