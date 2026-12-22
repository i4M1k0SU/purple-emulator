// Part of core/host/m32run.cpp: the --dyncast probe: which subobject __dynamic_cast lands on.
        if (do_dyncast) {
            hdr("dynamic_cast");
            // __dynamic_cast asked the way a guest asks it: a pointer to a
            // subobject, the static type it has, the type wanted and the
            // compiler's hint, over objects, vtables and type_infos written
            // here word by word.
            //
            // What is being asked is which rule decides. The cast was first
            // answered as "the one public subobject of the wanted type in the
            // whole object", which is the rule for a cross-cast and is the
            // wrong one for a downcast: a downcast asks whether the pointer
            // given is a public base of an object of the wanted type, and has
            // nothing to say about how the rest of the object got to that one.
            // So a class that keeps an interface as a private base, and is
            // handed about as a pointer to the root that interface also
            // derives from, casts to the interface on a device and cast to
            // null here.
            //
            // Each line is the answer as a distance from the start of the
            // whole object, or "null".
            constexpr uint32_t kScratch = 0xB2000000u, kSpan = 0x20000u;
            {
                std::string perr;
                if (!memory.mapRange(kScratch, kSpan, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(kScratch), 0, kSpan);
            const uint32_t sp = kScratch + kSpan - 4096;
            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);

            // The type_infos, as --ehcatch makes them: a kind is its vptr and
            // nothing else, so three words nobody else points at are the
            // three class kinds once the bridge is told which is which.
            const uint32_t vptrs = kScratch + 0x100;
            enum { kClass = 0, kSi = 1, kVmi = 2 };
            for (int k = kClass; k <= kVmi; ++k)
                bridge.libc().setRttiVptrForProbe(bridge, k, vptrs + k * 16);
            uint32_t names = kScratch + 0x400, infos = kScratch + 0x1000;
            auto info = [&](int kind, const char* name,
                            std::initializer_list<uint32_t> rest) {
                const uint32_t at = infos, name_at = names;
                memcpy(memory.host(name_at), name, strlen(name) + 1);
                names += 16;
                memory.write<uint32_t>(at, vptrs + kind * 16);
                memory.write<uint32_t>(at + 4, name_at);
                uint32_t off = 8;
                for (uint32_t v : rest) { memory.write<uint32_t>(at + off, v); off += 4; }
                infos += 0x40;
                return at;
            };
            // A base record's second word: flags in the low byte and above
            // them the offset -- the base's own for a non-virtual base, and
            // for a virtual one where in the vtable the offset is kept.
            constexpr uint32_t kVirtual = 1, kPublic = 2, kPrivate = 0;
            constexpr int32_t kVbaseSlot = -12;
            auto base = [](int32_t off, uint32_t flags) {
                return (static_cast<uint32_t>(off) << 8) | flags;
            };
            // A vtable as far as a cast reads one: the virtual base's offset,
            // the distance back to the whole object, and the whole object's
            // type, all three behind the address a vptr holds.
            uint32_t tables = kScratch + 0x4000;
            auto vtable = [&](int32_t to_top, uint32_t whole_type, int32_t vbase) {
                const uint32_t point = tables + 12;
                memory.write<uint32_t>(point - 12, static_cast<uint32_t>(vbase));
                memory.write<uint32_t>(point - 8, static_cast<uint32_t>(to_top));
                memory.write<uint32_t>(point - 4, whole_type);
                tables += 32;
                return point;
            };
            uint32_t objects = kScratch + 0x8000;
            // An object of `whole_type` whose subobjects' vptrs are at `at`,
            // with the virtual base -- if it has one -- at `vbase`.
            auto object = [&](uint32_t whole_type, std::initializer_list<int32_t> at,
                              int32_t vbase) {
                const uint32_t o = objects;
                objects += 0x40;
                for (int32_t off : at)
                    memory.write<uint32_t>(o + off, vtable(-off, whole_type, vbase - off));
                return o;
            };
            auto cast = [&](const char* what, uint32_t whole, int32_t src_off,
                            uint32_t src_type, uint32_t dst_type, int32_t hint) {
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                probe.cpu().r[0] = whole + src_off;
                probe.cpu().r[1] = src_type;
                probe.cpu().r[2] = dst_type;
                probe.cpu().r[3] = static_cast<uint32_t>(hint);
                std::string why;
                if (!bridge.libc().call("___dynamic_cast", probe, bridge, &why))
                    printf("  %-28s  refused: %s\n", what, why.c_str());
                else if (!probe.cpu().r[0])
                    printf("  %-28s  null\n", what);
                else
                    printf("  %-28s  %+d\n", what,
                           static_cast<int32_t>(probe.cpu().r[0] - whole));
            };

            // struct O { virtual ~O(); };  struct D : virtual O {};
            // class P : public virtual O, D {};
            // The interface D is a private base, first in the object, and O is
            // the one virtual base after it. An O* that is a P is a D's O.
            const uint32_t tO = info(kClass, "1O", {});
            const uint32_t tD = info(kVmi, "1D", {0, 1, tO, base(kVbaseSlot, kVirtual | kPublic)});
            const uint32_t tP = info(kVmi, "1P", {0, 2, tO, base(kVbaseSlot, kVirtual | kPublic),
                                                  tD, base(0, kPrivate)});
            const uint32_t p = object(tP, {0, 4}, 4);
            cast("private base, from its root", p, 4, tO, tD, -1);
            // The hint is the compiler's and a device takes its word: -2 says
            // the source type is no public base of the wanted one, so the
            // same cast is left to the cross-cast rule, which a private base
            // does not pass.
            cast("...hinted as no base", p, 4, tO, tD, -2);

            // struct A { virtual ~A(); };  struct X { virtual ~X(); };
            // struct B : A {};  struct C : X, A {};  class E : public X, A {};
            // class F : public X, B {};  -- the second base four bytes in.
            const uint32_t tA = info(kClass, "1A", {});
            const uint32_t tX = info(kClass, "1X", {});
            const uint32_t tB = info(kSi, "1B", {tA});
            const uint32_t tC = info(kVmi, "1C", {0, 2, tX, base(0, kPublic),
                                                  tA, base(4, kPublic)});
            const uint32_t tE = info(kVmi, "1E", {0, 2, tX, base(0, kPublic),
                                                  tA, base(4, kPrivate)});
            const uint32_t tF = info(kVmi, "1F", {0, 2, tX, base(0, kPublic),
                                                  tB, base(4, kPrivate)});
            const uint32_t b = object(tB, {0}, 0);
            const uint32_t c = object(tC, {0, 4}, 0);
            const uint32_t e = object(tE, {0, 4}, 0);
            const uint32_t f = object(tF, {0, 4}, 0);
            cast("public downcast", b, 0, tA, tB, 0);
            cast("public downcast, base moved", c, 4, tA, tC, 4);
            cast("...with no hint", c, 4, tA, tC, -1);
            cast("public cross-cast", c, 0, tX, tA, -2);
            cast("cross-cast to private base", e, 0, tX, tA, -2);
            cast("downcast from private base", e, 4, tA, tE, -2);
            // A private base that is itself derived: the A inside F's B casts
            // to that B, whatever F thinks of B. The offset hint is believed
            // as a device believes it, so one that does not lead from the
            // pointer to the B says the pointer is not that B's base.
            cast("private derived, from base", f, 4, tA, tB, 0);
            cast("...with no hint", f, 4, tA, tB, -1);
            cast("...hinted four bytes off", f, 4, tA, tB, 4);

            // struct M : B {};  struct N : B {};  struct W : M, N, X {};
            // Two Bs and two As, all public. An A* is the base of one B and
            // casts to that one; and of the one W, though the hint for that
            // says only that A is a base of W more than once. From the X
            // beside them neither B is nearer than the other.
            const uint32_t tM = info(kSi, "1M", {tB});
            const uint32_t tN = info(kSi, "1N", {tB});
            const uint32_t tW = info(kVmi, "1W", {1, 3, tM, base(0, kPublic),
                                                  tN, base(4, kPublic),
                                                  tX, base(8, kPublic)});
            const uint32_t w = object(tW, {0, 4, 8}, 0);
            cast("one of two, the one held", w, 4, tA, tB, 0);
            cast("...with no hint", w, 4, tA, tB, -1);
            cast("whole, from a repeated base", w, 4, tA, tW, -3);
            cast("cross-cast to one of two", w, 8, tX, tB, -2);

            // struct V { virtual ~V(); };  struct T : virtual V {};
            // struct L : T {};  struct R : T {};  struct Z : L, R {};
            // One V shared by two Ts: the V is a base of both, and a cast to
            // T has no one T to answer with.
            const uint32_t tV = info(kClass, "1V", {});
            const uint32_t tT = info(kVmi, "1T", {0, 1, tV, base(kVbaseSlot, kVirtual | kPublic)});
            const uint32_t tL = info(kSi, "1L", {tT});
            const uint32_t tR = info(kSi, "1R", {tT});
            const uint32_t tZ = info(kVmi, "1Z", {2, 2, tL, base(0, kPublic),
                                                  tR, base(4, kPublic)});
            const uint32_t z = object(tZ, {0, 4, 8}, 8);
            cast("ambiguous downcast", z, 8, tV, tT, -1);
            cast("...and past it to the whole", z, 8, tV, tZ, -1);
            cast("...and to one side", z, 8, tV, tR, -1);
            return 0;
        }
