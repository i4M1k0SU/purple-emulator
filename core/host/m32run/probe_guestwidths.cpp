// Part of core/host/m32run.cpp: main's probe --guestwidths.
        if (guestwidths_file) {
            hdr("the guest's widths of framework methods, through a recording stand-in");
            // Each line of the file is a framework method -- the class that
            // declares it, + or -, the selector, this side's encoding and the
            // guest's, as tools/generate_guest_widths.py read them out of the
            // SDK's headers -- and each is sent here as a guest compiled
            // against those headers sends it: every argument in the guest's
            // own width, in r2, r3 and on the stack, a struct return through
            // objc_msgSend_stret. The method it reaches is a stand-in made
            // here, on a class below one of the declaring class's name (the
            // framework's own where this side has it), which records the
            // bits that arrived, writes known bits through every pointer to a
            // number or a struct, and answers known bits. Every pointer the
            // guest passes is to a slot fenced by eight bytes of 0xA5 on each
            // side. What arrived is held to the guest's values converted to
            // this side's types, what the guest's memory holds afterwards to
            // the stand-in's written values in the guest's types with the
            // fences whole, and what came back to the answer in the guest's
            // type. One line a method, and a count.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0700000u, span = 0x10000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            const uint32_t plain =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            const uint32_t stret_trap =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend_stret"));
            if (plain == UINT32_MAX || stret_trap == UINT32_MAX) {
                printf("  this image imports no objc_msgSend or no objc_msgSend_stret\n");
                return 1;
            }
            FILE* in = fopen(guestwidths_file, "r");
            if (!in) {
                fprintf(stderr, "error: cannot read %s\n", guestwidths_file);
                return 1;
            }

            // ---- one position of an encoding
            struct Scalar {
                char hk, gk;          // this side's letter and the guest's
                uint32_t hsize, gsize, hoff, goff;
            };
            struct Pos {
                // 'v' nothing, 's' a number, 'S' a struct by value, 'P' a
                // pointer to a number, 'R' a pointer to a struct, 'X' a
                // pointer the stand-in leaves alone, 'O' an object, a
                // selector, a block, a function or a C string, passed as nil.
                char kind = 'v';
                char hk = 0, gk = 0;
                std::vector<Scalar> fields;  // 'S' and 'R'
                uint32_t hsize = 0, gsize = 0, galign = 4;
                ffi_type* ffi = nullptr;
                std::vector<ffi_type*> elems;
                ffi_type st{};
            };
            auto hostSize = [](char k) -> uint32_t {
                switch (k) {
                    case 'c': case 'C': case 'B': return 1;
                    case 's': case 'S': return 2;
                    case 'i': case 'I': case 'f': return 4;
                    case 'l': case 'L': case 'q': case 'Q': case 'd': return 8;
                    case '@': case '#': case ':': case '*': case '^': return 8;
                    default: return 0;
                }
            };
            auto guestSize = [](char k) -> uint32_t {
                switch (k) {
                    case 'c': case 'C': case 'B': return 1;
                    case 's': case 'S': return 2;
                    case 'i': case 'I': case 'l': case 'L': case 'f': return 4;
                    case 'q': case 'Q': case 'd': return 8;
                    case '@': case '#': case ':': case '*': case '^': return 4;
                    default: return 0;
                }
            };
            auto scalarFfi = [](char k) -> ffi_type* {
                switch (k) {
                    case 'c': return &ffi_type_sint8;
                    case 'C': case 'B': return &ffi_type_uint8;
                    case 's': return &ffi_type_sint16;
                    case 'S': return &ffi_type_uint16;
                    case 'i': return &ffi_type_sint32;
                    case 'I': return &ffi_type_uint32;
                    case 'l': case 'q': return &ffi_type_sint64;
                    case 'L': case 'Q': return &ffi_type_uint64;
                    case 'f': return &ffi_type_float;
                    case 'd': return &ffi_type_double;
                    case '@': case '#': case ':': case '*': case '^': return &ffi_type_pointer;
                    default: return nullptr;
                }
            };
            // The encoding a type at a time, qualifiers dropped.
            auto split = [](const std::string& enc) {
                std::vector<std::string> out;
                size_t i = 0;
                while (i < enc.size()) {
                    while (i < enc.size() && strchr("rnNoORV", enc[i])) ++i;
                    const size_t from = i;
                    // pointers, then what they point at
                    while (i < enc.size() && enc[i] == '^') {
                        ++i;
                        while (i < enc.size() && strchr("rnNoORV", enc[i])) ++i;
                    }
                    if (i < enc.size() && (enc[i] == '{' || enc[i] == '(' || enc[i] == '[')) {
                        int depth = 0;
                        for (; i < enc.size(); ++i) {
                            if (strchr("{([", enc[i])) ++depth;
                            else if (strchr("})]", enc[i]) && --depth == 0) { ++i; break; }
                        }
                    } else if (i < enc.size() && enc[i] == '@') {
                        ++i;
                        if (i < enc.size() && enc[i] == '?') ++i;
                    } else if (i < enc.size()) {
                        ++i;
                    }
                    out.push_back(enc.substr(from, i - from));
                }
                return out;
            };
            // A struct's scalars, flattened as the bridge flattens them: an
            // array, a union or a bitfield is not taken here.
            std::function<bool(const char*&, std::string&)> letters =
                [&](const char*& p, std::string& out) -> bool {
                if (*p != '{') return false;
                ++p;
                while (*p && *p != '=' && *p != '}') ++p;
                if (*p == '}') { ++p; return true; }
                if (*p != '=') return false;
                ++p;
                while (*p && *p != '}') {
                    if (*p == '{') {
                        if (!letters(p, out)) return false;
                        continue;
                    }
                    if (*p == '^') {
                        out.push_back('^');
                        ++p;
                        if (*p == '?') { ++p; continue; }
                        if (*p == '{') {
                            int depth = 0;
                            for (; *p; ++p) {
                                if (*p == '{') ++depth;
                                else if (*p == '}' && --depth == 0) { ++p; break; }
                            }
                        } else if (*p) {
                            ++p;
                        }
                        continue;
                    }
                    if (*p == '@') {
                        out.push_back('@');
                        ++p;
                        if (*p == '?') ++p;
                        continue;
                    }
                    if (!hostSize(*p) || *p == 'b') return false;
                    out.push_back(*p++);
                }
                if (*p != '}') return false;
                ++p;
                return true;
            };
            auto structOf = [&](const std::string& h, const std::string& g, Pos& pos) -> bool {
                std::string hl, gl;
                const char* hp = h.c_str();
                const char* gp = g.c_str();
                if (!letters(hp, hl) || !letters(gp, gl) || hl.size() != gl.size() || hl.empty())
                    return false;
                uint32_t ho = 0, go = 0, ha = 1, ga = 1;
                for (size_t i = 0; i < hl.size(); ++i) {
                    Scalar s{hl[i], gl[i], hostSize(hl[i]), guestSize(gl[i]), 0, 0};
                    if (!s.hsize || !s.gsize) return false;
                    const uint32_t gal = s.gsize < 4 ? s.gsize : 4;
                    ho = (ho + s.hsize - 1) & ~(s.hsize - 1);
                    go = (go + gal - 1) & ~(gal - 1);
                    s.hoff = ho;
                    s.goff = go;
                    ho += s.hsize;
                    go += s.gsize;
                    ha = std::max(ha, s.hsize);
                    ga = std::max(ga, gal);
                    pos.fields.push_back(s);
                    pos.elems.push_back(scalarFfi(hl[i]));
                }
                pos.hsize = (ho + ha - 1) & ~(ha - 1);
                pos.gsize = (go + ga - 1) & ~(ga - 1);
                pos.galign = ga;
                pos.elems.push_back(nullptr);
                return true;
            };
            // A union, an array or a bitfield anywhere in a type, a struct's
            // name aside.
            auto notTaken = [](const std::string& t) {
                bool in_name = false;
                for (size_t i = 0; i < t.size(); ++i) {
                    const char c = t[i];
                    if (c == '{') { in_name = true; continue; }
                    if (in_name) {
                        if (c == '=' || c == '}') in_name = false;
                        continue;
                    }
                    if (c == '(' || c == '[') return true;
                    if (c == 'b' && i + 1 < t.size() && t[i + 1] >= '0' && t[i + 1] <= '9')
                        return true;
                }
                return false;
            };
            auto posOf = [&](const std::string& h, const std::string& g, Pos& pos) -> bool {
                if (h == "v") { pos.kind = 'v'; pos.ffi = &ffi_type_void; return true; }
                if (notTaken(h) || notTaken(g)) return false;
                if (h[0] == '{') {
                    if (g[0] != '{' || !structOf(h, g, pos)) return false;
                    pos.kind = 'S';
                    pos.st.type = FFI_TYPE_STRUCT;
                    pos.st.elements = pos.elems.data();
                    pos.ffi = &pos.st;
                    return true;
                }
                pos.ffi = scalarFfi(h[0]);
                if (!pos.ffi) return false;
                if (h[0] == '^') {
                    if (h == "^?" || g[0] != '^') { pos.kind = 'O'; return true; }
                    const std::string ht = h.substr(1), gt = g.substr(1);
                    if (ht.empty() || gt.empty()) return false;
                    // A struct that declares no members is a CoreFoundation
                    // type, a token the bridge stands an object for: nil.
                    if (ht[0] == '{' && ht.find("=}") != std::string::npos) {
                        pos.kind = 'O';
                        return true;
                    }
                    if (ht[0] == '{') {
                        if (gt[0] != '{' || !structOf(ht, gt, pos)) { pos.kind = 'X'; return true; }
                        pos.kind = 'R';
                        return true;
                    }
                    if (ht.size() == 1 && gt.size() == 1 && strchr("cCBsSiIlLqQfd", ht[0]) &&
                        strchr("cCBsSiIlLqQfd", gt[0])) {
                        pos.kind = 'P';
                        pos.hk = ht[0];
                        pos.gk = gt[0];
                        pos.hsize = hostSize(ht[0]);
                        pos.gsize = guestSize(gt[0]);
                        return true;
                    }
                    pos.kind = 'X';
                    return true;
                }
                if (strchr("@#:*", h[0])) {
                    pos.kind = 'O';
                    pos.hk = h[0];
                    return true;
                }
                if (g.size() != 1 || !guestSize(g[0])) return false;
                pos.kind = 's';
                pos.hk = h[0];
                pos.gk = g[0];
                pos.hsize = hostSize(h[0]);
                pos.gsize = guestSize(g[0]);
                return true;
            };

            // ---- values
            //
            // The guest's value of a scalar, as the bits of its own type (up
            // to eight bytes), seeded by where it is; that value as this
            // side's type has it; what the stand-in writes or answers, as
            // this side's type has it; and that as the guest's type has it.
            // Static, because the stand-in is a plain function.
            struct Values {
                static uint64_t guestValue(char gk, uint32_t n) {
                    switch (gk) {
                        case 'f': {
                            const float f = 0.75f + 1.5f * static_cast<float>(n);
                            uint32_t b;
                            memcpy(&b, &f, 4);
                            return b;
                        }
                        case 'd': {
                            const double d = 4096.0 + n + 1.0 / 3.0;
                            uint64_t b;
                            memcpy(&b, &d, 8);
                            return b;
                        }
                        case 'i': case 'l':
                            return static_cast<uint32_t>(-static_cast<int32_t>(0x10000 + 7 * n));
                        // Below the top bit: a struct's NSUInteger is
                        // widened as an NSInteger is (guestStructToNative),
                        // which is not the question here.
                        case 'I': case 'L': return 0x10000000u + n;
                        case 'q': return 0xF0E0D0C0B0A09080ull + n;
                        case 'Q': return 0x0102030405060708ull + (static_cast<uint64_t>(n) << 40);
                        case 'c': case 'C': case 'B': return 1;
                        case 's': case 'S': return 0x1200u + n;
                        default: return 0;
                    }
                }
                static uint64_t toHost(char hk, char gk, uint64_t g) {
                    if (hk == 'd') {
                        double d;
                        if (gk == 'f') {
                            float f;
                            const uint32_t b = static_cast<uint32_t>(g);
                            memcpy(&f, &b, 4);
                            d = f;
                        } else {
                            memcpy(&d, &g, 8);
                        }
                        uint64_t b;
                        memcpy(&b, &d, 8);
                        return b;
                    }
                    if (hk == 'q' || hk == 'l') {
                        if (gk == 'q' || gk == 'Q') return g;
                        return static_cast<uint64_t>(
                            static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(g))));
                    }
                    if (hk == 'Q' || hk == 'L') {
                        if (gk == 'q' || gk == 'Q') return g;
                        return static_cast<uint32_t>(g);
                    }
                    return g;
                }
                static uint64_t hostOut(char hk, uint32_t n) {
                    switch (hk) {
                        case 'd': {
                            const double d = -1234.0 - n - 1.0 / 7.0;
                            uint64_t b;
                            memcpy(&b, &d, 8);
                            return b;
                        }
                        case 'f': {
                            const float f = -2.5f - static_cast<float>(n);
                            uint32_t b;
                            memcpy(&b, &f, 4);
                            return b;
                        }
                        case 'q': case 'l': return 0xA1B2C3D4E5F60718ull + n;
                        case 'Q': case 'L': return 0x1122334455667788ull + n;
                        case 'i': return static_cast<uint32_t>(-77 - static_cast<int32_t>(n));
                        case 'I': return 0x13572468u + n;
                        case 'c': case 'C': case 'B': return 1;
                        case 's': case 'S': return 0x3400u + n;
                        default: return 0;
                    }
                }
                static uint64_t toGuest(char hk, char gk, uint64_t h) {
                    if (hk == 'd' && gk == 'f') {
                        double d;
                        memcpy(&d, &h, 8);
                        const float f = static_cast<float>(d);
                        uint32_t b;
                        memcpy(&b, &f, 4);
                        return b;
                    }
                    if ((hk == 'q' || hk == 'Q' || hk == 'l' || hk == 'L') && gk != 'q' && gk != 'Q')
                        return static_cast<uint32_t>(h);
                    return h;
                }
            };
            auto guestValue = &Values::guestValue;
            auto toHost = &Values::toHost;
            auto hostOut = &Values::hostOut;
            auto toGuest = &Values::toGuest;
            auto putBytes = [](uint8_t* at, uint64_t v, uint32_t size) { memcpy(at, &v, size); };
            auto getBytes = [](const uint8_t* at, uint32_t size) {
                uint64_t v = 0;
                memcpy(&v, at, size);
                return v;
            };

            // ---- the stand-in
            //
            // One libffi closure a method, built from this side's encoding;
            // what it was handed is kept in the case.
            struct Case {
                std::vector<Pos> pos;  // [0] the return, [1] self, [2] _cmd, then the arguments
                int ran = 0;
                void* self = nullptr;
                std::vector<std::vector<uint8_t>> got;      // each argument's bits
                std::vector<std::vector<uint8_t>> pointee;  // what a pointer led to, before the write
                std::vector<void*> ptr;                     // the pointer itself
            };
            struct Fake {
                static void call(ffi_cif*, void* ret, void** args, void* user) {
                    Case& c = *static_cast<Case*>(user);
                    ++c.ran;
                    // The call's arguments start at self, the positions'
                    // at the return: position i is args[i - 1].
                    for (size_t i = 3; i < c.pos.size(); ++i) {
                        const Pos& p = c.pos[i];
                        const uint32_t n = static_cast<uint32_t>(i);
                        const uint32_t size = p.kind == 'S' ? p.hsize : p.ffi ? (uint32_t)p.ffi->size : 0;
                        c.got[i].assign(static_cast<uint8_t*>(args[i - 1]),
                                        static_cast<uint8_t*>(args[i - 1]) + size);
                        if (p.kind != 'P' && p.kind != 'R') continue;
                        void* to = *static_cast<void**>(args[i - 1]);
                        c.ptr[i] = to;
                        if (!to) continue;
                        uint8_t* at = static_cast<uint8_t*>(to);
                        c.pointee[i].assign(at, at + p.hsize);
                        if (p.kind == 'P') {
                            const uint64_t v = Values::hostOut(p.hk, n);
                            memcpy(at, &v, p.hsize);
                        } else {
                            for (size_t k = 0; k < p.fields.size(); ++k) {
                                const Scalar& s = p.fields[k];
                                const uint64_t v = Values::hostOut(s.hk, n * 16 + (uint32_t)k);
                                memcpy(at + s.hoff, &v, s.hsize);
                            }
                        }
                    }
                    const Pos& r = c.pos[0];
                    if (r.kind == 's') {
                        const uint64_t v = Values::hostOut(r.hk, 0);
                        if (r.hsize < sizeof(ffi_arg)) {
                            ffi_arg a = 0;
                            if (r.hk == 'i') a = static_cast<ffi_arg>(static_cast<int64_t>(static_cast<int32_t>(v)));
                            else memcpy(&a, &v, r.hsize);
                            *static_cast<ffi_arg*>(ret) = a;
                        } else {
                            memcpy(ret, &v, r.hsize);
                        }
                    } else if (r.kind == 'S') {
                        uint8_t* at = static_cast<uint8_t*>(ret);
                        memset(at, 0, r.hsize);
                        for (size_t k = 0; k < r.fields.size(); ++k) {
                            const Scalar& s = r.fields[k];
                            const uint64_t v = Values::hostOut(s.hk, (uint32_t)k);
                            memcpy(at + s.hoff, &v, s.hsize);
                        }
                    } else if (r.kind == 'O' && r.hk == '@') {
                        // An object answered is the receiver, which an
                        // initialiser's caller is the only one to need.
                        void* self = *static_cast<void**>(args[0]);
                        memcpy(ret, &self, sizeof self);
                    } else if (r.kind != 'v' && r.ffi) {
                        memset(ret, 0, r.ffi->size < sizeof(ffi_arg) ? sizeof(ffi_arg) : r.ffi->size);
                    }
                }
            };

            // ---- a guest's method a framework calls
            //
            // Its trampoline is read by the guest's own encoding, position by
            // position. A method the guest spells v36@0:4^?8d12f20q24i32 --
            // a function pointer, an NSTimeInterval, a float, a long long and
            // an int -- is put on a class with class_replaceMethod as a
            // guest's own is, and called from this side; the guest's code
            // stores r0 to r3 and the five words on its stack, and they are
            // held to the guest's layout of the five arguments. The frame
            // offset after `^?` was once read as a type of its own, and every
            // argument after it was the one before it: the interval then went
            // over as a float's four bytes.
            {
                const uint32_t code = scratch + 0x8000, out = scratch + 0x9000;
                const uint32_t words[] = {
                    0xe3000000u | ((out & 0xffffu) >> 12) << 16 | 12u << 12 | (out & 0xfffu),
                    0xe3400000u | ((out >> 16) >> 12) << 16 | 12u << 12 | ((out >> 16) & 0xfffu),
                    0xe8ac000fu,  // stmia r12!, {r0-r3}
                    0xe89d000fu,  // ldmia sp, {r0-r3}
                    0xe8ac000fu,  // stmia r12!, {r0-r3}
                    0xe59d0010u,  // ldr r0, [sp, #16]
                    0xe58c0000u,  // str r0, [r12]
                    0xe12fff1eu,  // bx lr
                };
                memset(memory.host(scratch + 0x8000), 0, 0x2000);
                for (size_t k = 0; k < sizeof words / sizeof *words; ++k)
                    memory.write<uint32_t>(code + 4u * static_cast<uint32_t>(k), words[k]);
                noteCodeCopiedOutOfAnImage(code, sizeof words);
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = scratch + 0x7000;
                const StopReason warm = probe.callPointer(code, {0}, 1000);
                const uint32_t types = scratch + 0x9800;
                const char* const spelled = "v36@0:4^?8d12f20q24i32";
                memcpy(memory.host(types), spelled, strlen(spelled) + 1);
                const uint32_t replace = loader.importIndexForTrap(
                    loader.trapForSymbol("_class_replaceMethod"));
                Class holder = objc_allocateClassPair(objc_getClass("NSObject"),
                                                      "Ios32WidthsGuestMethod", 0);
                if (holder) objc_registerClassPair(holder);
                bool installed = false;
                if (warm == StopReason::Returned && holder && replace != UINT32_MAX) {
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().r[0] = bridge.handleFor((void*)holder);
                    probe.cpu().r[1] =
                        bridge.guestSelector("probeRecordFn:interval:scale:count:index:");
                    probe.cpu().r[2] = code;
                    probe.cpu().r[3] = types;
                    probe.cpu().sp() = scratch + 0x7000;
                    probe.cpu().lr() = 0;
                    installed = bridge.dispatch(probe, replace).handled;
                }
                if (!installed) {
                    printf("  guest method: not installed\n");
                } else {
                    memset(memory.host(out), 0xA5, 0x40);
                    const double d = 4096.25 + 1.0 / 3.0;
                    const float f = 2.75f;
                    const int64_t q = static_cast<int64_t>(0xF0E0D0C0B0A09080ull);
                    const int32_t i = -77;
                    using Call = void (*)(void*, SEL, void*, double, float, long long, int);
                    void* object = class_createInstance(holder, 0);
                    reinterpret_cast<Call>(objc_msgSend)(
                        object, sel_registerName("probeRecordFn:interval:scale:count:index:"),
                        nullptr, d, f, q, i);
                    uint64_t db;
                    uint32_t fb;
                    memcpy(&db, &d, 8);
                    memcpy(&fb, &f, 4);
                    const uint32_t want[] = {0, static_cast<uint32_t>(db),
                                             static_cast<uint32_t>(db >> 32), fb,
                                             static_cast<uint32_t>(q),
                                             static_cast<uint32_t>(static_cast<uint64_t>(q) >> 32),
                                             static_cast<uint32_t>(i)};
                    std::string got, wrong;
                    char w[16];
                    for (uint32_t k = 2; k < 9; ++k) {
                        const uint32_t v = memory.read<uint32_t>(out + 4 * k);
                        snprintf(w, sizeof w, "%s%08x", got.empty() ? "" : " ", v);
                        got += w;
                        if (v != want[k - 2]) wrong = "wrong";
                    }
                    printf("  guest method %s: r2..r3 and the stack held %s\n",
                           wrong.empty() ? "ok" : "FAIL", got.c_str());
                }
            }

            // ---- one Method, two classes of the table
            //
            // A Method that a CGFloat's class and a double's class both
            // inherit is sent to an object of each in turn, as a guest sends
            // it: the shape the Method's send had for one class is not the
            // other's. The pair is two classes of the table this side does not
            // have, made here below one class that holds the method.
            {
                // UIKit's first, which a Mac process never has.
                static const char* const kPairs[][3] = {
                    {"UIPercentDrivenInteractiveTransition", "UIViewPropertyAnimator", "duration"},
                    {"UIWritingToolsCoordinatorAnimationParameters", "UIViewPropertyAnimator",
                     "delay"},
                    {"SKNode", "CLLocation", "speed"},
                    {"MKMapCamera", "CMAttitude", "pitch"},
                    {"SCNLight", "SCNCamera", "zNear"},
                };
                const char* const* pair = nullptr;
                for (const auto& p : kPairs) {
                    if (!objc_getClass(p[0]) && !objc_getClass(p[1])) {
                        pair = p;
                        break;
                    }
                }
                if (!pair) {
                    printf("  one Method: no pair of the table's classes is free here\n");
                } else {
                    Class shared = objc_allocateClassPair(objc_getClass("NSObject"),
                                                          "Ios32WidthsShared", 0);
                    using Answer = double (*)(void*, SEL);
                    class_addMethod(shared, sel_registerName(pair[2]),
                                    reinterpret_cast<IMP>(static_cast<Answer>(
                                        +[](void*, SEL) -> double { return 4100.0 + 1.0 / 3.0; })),
                                    "d16@0:8");
                    objc_registerClassPair(shared);
                    Class narrow = objc_allocateClassPair(shared, pair[0], 0);
                    objc_registerClassPair(narrow);
                    Class wide = objc_allocateClassPair(shared, pair[1], 0);
                    objc_registerClassPair(wide);
                    const double v = 4100.0 + 1.0 / 3.0;
                    const float vf = static_cast<float>(v);
                    uint64_t vb;
                    uint32_t vfb;
                    memcpy(&vb, &v, 8);
                    memcpy(&vfb, &vf, 4);
                    const uint32_t objects[2] = {bridge.handleFor(class_createInstance(narrow, 0)),
                                                 bridge.handleFor(class_createInstance(wide, 0))};
                    for (int round = 0; round < 4; ++round) {
                        const int which = round % 2;
                        for (uint32_t& r : probe.cpu().r) r = 0;
                        probe.cpu().r[0] = objects[which];
                        probe.cpu().r[1] = bridge.guestSelector(pair[2]);
                        probe.cpu().r[2] = 0xA5A5A5A5u;
                        probe.cpu().sp() = scratch + 0x7000;
                        probe.cpu().lr() = scratch + 0x40;
                        probe.cpu().pc() = 0;
                        const bool handled = bridge.dispatch(probe, plain).handled;
                        const uint32_t r0 = probe.cpu().r[0], r1 = probe.cpu().r[1];
                        const bool right = handled && (which == 0
                                                           ? r0 == vfb
                                                           : r0 == static_cast<uint32_t>(vb) &&
                                                                 r1 == static_cast<uint32_t>(vb >> 32));
                        printf("  one Method %s -[%s %s] (send %d): r0 %08x r1 %08x\n",
                               right ? "ok" : "FAIL", pair[which], pair[2], round + 1, r0, r1);
                    }
                }
            }

            int n_ok = 0, n_fail = 0, n_declined = 0, n_unreached = 0, n_skipped = 0;
            char line[8192];
            uint32_t case_no = 0;
            std::map<std::string, Class> stand_ins;
            while (fgets(line, sizeof line, in)) {
                std::string l(line);
                while (!l.empty() && (l.back() == '\n' || l.back() == '\r')) l.pop_back();
                if (l.empty() || l[0] == '#') continue;
                std::vector<std::string> col;
                for (size_t from = 0;;) {
                    const size_t tab = l.find('\t', from);
                    col.push_back(l.substr(from, tab == std::string::npos ? std::string::npos
                                                                          : tab - from));
                    if (tab == std::string::npos) break;
                    from = tab + 1;
                }
                if (col.size() != 5) continue;
                const std::string& decl = col[0];
                const bool meta = col[1] == "+";
                const std::string& sel = col[2];
                const std::string label =
                    std::string(meta ? "+[" : "-[") + (decl.empty() ? "*" : decl) + " " + sel + "]";
                const std::vector<std::string> ht = split(col[3]), gt = split(col[4]);
                auto skip = [&](const char* why) {
                    ++n_skipped;
                    printf("  skip %s: %s\n", label.c_str(), why);
                };
                if (ht.size() != gt.size() || ht.size() < 3) { skip("the encodings do not pair"); continue; }
                auto* c = new Case();  // kept: the closure holds it for the process
                c->pos.resize(ht.size());
                bool readable = true;
                for (size_t i = 0; i < ht.size() && readable; ++i) {
                    std::string h = ht[i], g = gt[i];
                    auto strip = [](std::string s) {
                        size_t k = 0;
                        while (k < s.size() && strchr("rnNoORV", s[k])) ++k;
                        return s.substr(k);
                    };
                    h = strip(h);
                    g = strip(g);
                    if (h.size() > 1 && h[0] == '^') h = "^" + strip(h.substr(1));
                    if (g.size() > 1 && g[0] == '^') g = "^" + strip(g.substr(1));
                    readable = posOf(h, g, c->pos[i]);
                }
                if (!readable) { skip("a union, an array, a bitfield or a type not taken"); continue; }
                const Pos& rp = c->pos[0];
                const bool via_stret = rp.kind == 'S';
                if (via_stret && rp.gsize <= 4) { skip("a struct returned in r0"); continue; }
                c->got.resize(ht.size());
                c->pointee.resize(ht.size());
                c->ptr.assign(ht.size(), nullptr);
                ++case_no;

                // The class: below one of the declaring class's name.
                Class base = nil;
                if (!decl.empty()) {
                    auto si = stand_ins.find(decl);
                    if (si != stand_ins.end()) {
                        base = si->second;
                    } else {
                        base = objc_getClass(decl.c_str());
                        if (!base) {
                            base = objc_allocateClassPair(objc_getClass("NSObject"), decl.c_str(), 0);
                            if (base) objc_registerClassPair(base);
                        }
                        stand_ins[decl] = base;
                    }
                } else {
                    base = objc_getClass("NSObject");
                }
                if (!base) { skip("no class of the name could be made"); continue; }
                char sub_name[64];
                snprintf(sub_name, sizeof sub_name, "Ios32WidthsCase%u", case_no);
                Class sub = objc_allocateClassPair(base, sub_name, 0);
                if (!sub) { skip("no class below it could be made"); continue; }
                objc_registerClassPair(sub);
                // Initialised here, where what a framework raises in its
                // +initialize can be caught: CloudKit's refuses a class below
                // one of its own.
                bool refused = false;
                try {
                    using Ask = void* (*)(void*, SEL);
                    reinterpret_cast<Ask>(objc_msgSend)((void*)sub, sel_registerName("class"));
                } catch (...) {
                    refused = true;
                }
                if (refused) { skip("the framework's class refuses a class below it"); continue; }

                // The stand-in's call, by this side's encoding.
                std::vector<ffi_type*> args;
                for (size_t i = 1; i < c->pos.size(); ++i) args.push_back(c->pos[i].ffi);
                auto* cif = new ffi_cif;
                auto* argv_types = new ffi_type*[args.size()];
                std::copy(args.begin(), args.end(), argv_types);
                void* code = nullptr;
                auto* closure = static_cast<ffi_closure*>(ffi_closure_alloc(sizeof(ffi_closure), &code));
                if (ffi_prep_cif(cif, FFI_DEFAULT_ABI, static_cast<unsigned>(args.size()),
                                 c->pos[0].ffi, argv_types) != FFI_OK ||
                    !closure ||
                    ffi_prep_closure_loc(closure, cif, Fake::call, c, code) != FFI_OK) {
                    skip("no closure for this side's encoding");
                    continue;
                }
                std::string host_enc;
                for (const std::string& t : ht) host_enc += t;
                class_addMethod(meta ? object_getClass((id)sub) : sub, sel_registerName(sel.c_str()),
                                reinterpret_cast<IMP>(code), host_enc.c_str());
                // This side's own. As +alloc makes it where that gives one of the
                // class: a layer counts from the reference written there.
                void* receiver = (void*)sub;
                if (!meta) {
                    receiver = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                        (void*)sub, sel_registerName("alloc"));
                    if (!receiver || object_getClass((id)receiver) != sub)
                        receiver = (void*)class_createInstance(sub, 0);
                }
                const uint32_t recv = bridge.handleFor(receiver);

                // The guest's words, and the fenced slots its pointers lead to.
                memset(memory.host(scratch), 0xA5, span);
                uint32_t next = scratch + 0x100;
                auto slot = [&](uint32_t size) {
                    const uint32_t at = next + 8;
                    next = (at + size + 8 + 15) & ~15u;
                    return at;
                };
                std::vector<uint32_t> words;
                uint32_t ret_buf = 0;
                if (via_stret) {
                    ret_buf = slot(rp.gsize);
                    words.push_back(ret_buf);
                }
                words.push_back(recv);
                words.push_back(bridge.guestSelector(sel.c_str()));
                std::vector<uint32_t> slots(c->pos.size(), 0);
                for (size_t i = 3; i < c->pos.size(); ++i) {
                    const Pos& p = c->pos[i];
                    const uint32_t n = static_cast<uint32_t>(i);
                    auto pushValue = [&](uint64_t v, uint32_t size) {
                        words.push_back(static_cast<uint32_t>(v));
                        if (size == 8) words.push_back(static_cast<uint32_t>(v >> 32));
                    };
                    switch (p.kind) {
                        case 's': pushValue(guestValue(p.gk, n), p.gsize); break;
                        case 'S': {
                            std::vector<uint8_t> g((p.gsize + 3) & ~3u, 0);
                            for (size_t k = 0; k < p.fields.size(); ++k) {
                                const Scalar& s = p.fields[k];
                                putBytes(g.data() + s.goff, guestValue(s.gk, n * 16 + (uint32_t)k), s.gsize);
                            }
                            for (size_t o = 0; o < g.size(); o += 4) {
                                uint32_t w;
                                memcpy(&w, g.data() + o, 4);
                                words.push_back(w);
                            }
                            break;
                        }
                        case 'P': {
                            slots[i] = slot(p.gsize);
                            putBytes(memory.host(slots[i]), guestValue(p.gk, n), p.gsize);
                            words.push_back(slots[i]);
                            break;
                        }
                        case 'R': {
                            slots[i] = slot(p.gsize);
                            for (size_t k = 0; k < p.fields.size(); ++k) {
                                const Scalar& s = p.fields[k];
                                putBytes(memory.host(slots[i]) + s.goff,
                                         guestValue(s.gk, n * 16 + (uint32_t)k), s.gsize);
                            }
                            words.push_back(slots[i]);
                            break;
                        }
                        case 'X': {
                            // A pointer to something the stand-in leaves
                            // alone: four bytes of nought, fenced, which must
                            // come back as they went.
                            slots[i] = slot(4);
                            memset(memory.host(slots[i]), 0, 4);
                            words.push_back(slots[i]);
                            break;
                        }
                        default: words.push_back(0); break;
                    }
                }
                const uint32_t stack = (next + 0x400 + 15) & ~15u;
                for (size_t k = 0; k < words.size(); ++k) {
                    if (k < 4) probe.cpu().r[k] = words[k];
                    else memory.write<uint32_t>(stack + 4u * static_cast<uint32_t>(k - 4), words[k]);
                }
                for (size_t k = words.size(); k < 4; ++k) probe.cpu().r[k] = 0;
                const uint32_t back = scratch + 0x40;
                probe.cpu().sp() = stack;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                BridgeResult br;
                try {
                    br = bridge.dispatch(probe, via_stret ? stret_trap : plain);
                } catch (...) {
                    br.handled = false;
                    br.error = "raised out of the send";
                }
                if (!br.handled) {
                    ++n_declined;
                    printf("  declined %s: %s\n", label.c_str(), br.error.c_str());
                    continue;
                }
                if (!c->ran) {
                    ++n_unreached;
                    printf("  unreached %s: answered without the method\n", label.c_str());
                    continue;
                }

                // ---- what arrived, what was written back, what came back
                std::string wrong;
                char why[256];
                auto say = [&](const char* fmt, auto... a) {
                    snprintf(why, sizeof why, fmt, a...);
                    if (!wrong.empty()) wrong += "; ";
                    wrong += why;
                };
                auto fenced = [&](uint32_t at, uint32_t size) {
                    for (uint32_t k = 0; k < 8; ++k) {
                        if (memory.read<uint8_t>(at - 8 + k) != 0xA5 ||
                            memory.read<uint8_t>(at + size + k) != 0xA5)
                            return false;
                    }
                    return true;
                };
                for (size_t i = 3; i < c->pos.size(); ++i) {
                    const Pos& p = c->pos[i];
                    const uint32_t n = static_cast<uint32_t>(i);
                    const int arg = static_cast<int>(i) - 2;
                    if (p.kind == 's') {
                        const uint64_t want = toHost(p.hk, p.gk, guestValue(p.gk, n));
                        const uint64_t got = c->got[i].size() >= p.hsize ? getBytes(c->got[i].data(), p.hsize) : ~0ull;
                        uint64_t mask = p.hsize >= 8 ? ~0ull : ((1ull << (8 * p.hsize)) - 1);
                        if ((got & mask) != (want & mask))
                            say("argument %d (%c for the guest's %c) arrived as %016llx, not %016llx",
                                arg, p.hk, p.gk, (unsigned long long)got, (unsigned long long)(want & mask));
                    } else if (p.kind == 'S') {
                        for (size_t k = 0; k < p.fields.size(); ++k) {
                            const Scalar& s = p.fields[k];
                            const uint64_t want = toHost(s.hk, s.gk, guestValue(s.gk, n * 16 + (uint32_t)k));
                            const uint64_t got = c->got[i].size() >= s.hoff + s.hsize
                                                     ? getBytes(c->got[i].data() + s.hoff, s.hsize) : ~0ull;
                            const uint64_t mask = s.hsize >= 8 ? ~0ull : ((1ull << (8 * s.hsize)) - 1);
                            if ((got & mask) != (want & mask)) {
                                say("argument %d's field %zu (%c for the guest's %c) arrived as %016llx, not %016llx",
                                    arg, k, s.hk, s.gk, (unsigned long long)got, (unsigned long long)(want & mask));
                                break;
                            }
                        }
                    } else if (p.kind == 'P' || p.kind == 'R') {
                        if (!c->ptr[i]) {
                            say("argument %d's pointer arrived as nil", arg);
                            continue;
                        }
                        // What the pointer led to before the stand-in wrote.
                        if (p.kind == 'P') {
                            const uint64_t want = toHost(p.hk, p.gk, guestValue(p.gk, n));
                            const uint64_t got = getBytes(c->pointee[i].data(), p.hsize);
                            const uint64_t mask = p.hsize >= 8 ? ~0ull : ((1ull << (8 * p.hsize)) - 1);
                            if ((got & mask) != (want & mask))
                                say("argument %d led to %016llx, not %016llx", arg,
                                    (unsigned long long)got, (unsigned long long)(want & mask));
                            const uint64_t back_want = toGuest(p.hk, p.gk, hostOut(p.hk, n));
                            const uint64_t back_got = getBytes(memory.host(slots[i]), p.gsize);
                            const uint64_t gmask = p.gsize >= 8 ? ~0ull : ((1ull << (8 * p.gsize)) - 1);
                            if ((back_got & gmask) != (back_want & gmask))
                                say("argument %d's %c left %016llx in the guest's %u bytes, not %016llx",
                                    arg, p.gk, (unsigned long long)back_got, p.gsize,
                                    (unsigned long long)(back_want & gmask));
                        } else {
                            for (size_t k = 0; k < p.fields.size(); ++k) {
                                const Scalar& s = p.fields[k];
                                const uint64_t want = toHost(s.hk, s.gk, guestValue(s.gk, n * 16 + (uint32_t)k));
                                const uint64_t got = getBytes(c->pointee[i].data() + s.hoff, s.hsize);
                                const uint64_t mask = s.hsize >= 8 ? ~0ull : ((1ull << (8 * s.hsize)) - 1);
                                if ((got & mask) != (want & mask)) {
                                    say("argument %d's struct field %zu led to %016llx, not %016llx", arg, k,
                                        (unsigned long long)got, (unsigned long long)(want & mask));
                                    break;
                                }
                                const uint64_t back_want = toGuest(s.hk, s.gk, hostOut(s.hk, n * 16 + (uint32_t)k));
                                const uint64_t back_got = getBytes(memory.host(slots[i]) + s.goff, s.gsize);
                                const uint64_t gmask = s.gsize >= 8 ? ~0ull : ((1ull << (8 * s.gsize)) - 1);
                                if ((back_got & gmask) != (back_want & gmask)) {
                                    say("argument %d's struct field %zu left %016llx in the guest, not %016llx",
                                        arg, k, (unsigned long long)back_got,
                                        (unsigned long long)(back_want & gmask));
                                    break;
                                }
                            }
                        }
                        if (!fenced(slots[i], p.gsize))
                            say("argument %d's fences around its %u bytes were written", arg, p.gsize);
                    } else if (p.kind == 'X') {
                        if (!fenced(slots[i], 4) || memory.read<uint32_t>(slots[i]) != 0)
                            say("argument %d's slot or its fences were written", arg);
                    }
                }
                const uint32_t r0 = probe.cpu().r[0], r1 = probe.cpu().r[1];
                if (probe.cpu().pc() != back) say("came back to %08x, not the caller", probe.cpu().pc());
                if (rp.kind == 's') {
                    const uint64_t want = toGuest(rp.hk, rp.gk, hostOut(rp.hk, 0));
                    if (rp.gsize == 8) {
                        const uint64_t got = r0 | static_cast<uint64_t>(r1) << 32;
                        if (got != want)
                            say("answered r0 %08x r1 %08x, not %08x %08x for the guest's %c", r0, r1,
                                (uint32_t)want, (uint32_t)(want >> 32), rp.gk);
                    } else {
                        const uint32_t mask = rp.gsize >= 4 ? ~0u : ((1u << (8 * rp.gsize)) - 1);
                        if ((r0 & mask) != (static_cast<uint32_t>(want) & mask))
                            say("answered r0 %08x, not %08x for the guest's %c", r0,
                                static_cast<uint32_t>(want) & mask, rp.gk);
                    }
                } else if (rp.kind == 'S') {
                    for (size_t k = 0; k < rp.fields.size(); ++k) {
                        const Scalar& s = rp.fields[k];
                        const uint64_t want = toGuest(s.hk, s.gk, hostOut(s.hk, (uint32_t)k));
                        const uint64_t got = getBytes(memory.host(ret_buf) + s.goff, s.gsize);
                        const uint64_t gmask = s.gsize >= 8 ? ~0ull : ((1ull << (8 * s.gsize)) - 1);
                        if ((got & gmask) != (want & gmask)) {
                            say("answered field %zu as %016llx in the guest's buffer, not %016llx", k,
                                (unsigned long long)got, (unsigned long long)(want & gmask));
                            break;
                        }
                    }
                    if (!fenced(ret_buf, rp.gsize))
                        say("the fences around the guest's %u-byte buffer were written", rp.gsize);
                }
                if (wrong.empty()) {
                    ++n_ok;
                    printf("  ok %s\n", label.c_str());
                } else {
                    ++n_fail;
                    printf("  FAIL %s: %s\n", label.c_str(), wrong.c_str());
                }
            }
            fclose(in);
            printf("  methods: %d right, %d wrong, %d declined, %d answered without the method, "
                   "%d not taken\n",
                   n_ok, n_fail, n_declined, n_unreached, n_skipped);
            return n_fail ? 2 : 0;
        }
