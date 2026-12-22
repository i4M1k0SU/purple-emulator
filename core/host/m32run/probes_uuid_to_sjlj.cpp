// Part of core/host/m32run.cpp: main's probes --uuid, --blocks, --excl, --ehcatch and --sjlj.
        if (do_uuid) {
            // CFUUIDBytes, which crosses by value in both directions and by a
            // different rule each way.
            //
            // Checked against CoreFoundation's own formatter rather than
            // against itself: a round trip through these two shims alone would
            // pass while both were reading the sixteen bytes out of the wrong
            // registers, as long as they agreed. So the bytes go in by value
            // and come back out as a *string*, and the string is the published
            // spelling of those bytes -- which only the real CFUUID can write.
            hdr("cfuuid by value");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50070000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);
            const uint32_t stack_top = scratch + 4096 - 128;

            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack) -> uint32_t {
                uint32_t trap = 0;
                for (const auto& imp : loader.imports()) {
                    if (imp.symbol == sym) trap = imp.trap_addr;
                }
                if (!trap) trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (!trap || idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return 0;
                }
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + (at++) * 4, v);
                at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return 0;
                }
                return probe.cpu().r[0];
            };

            // The sixteen bytes and the string CoreFoundation spells them as.
            const uint8_t want[16] = {0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF,
                                      0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF};
            uint32_t words[4];
            memcpy(words, want, sizeof want);

            // In by value: the allocator in r0 and the sixteen bytes filling
            // r1, r2, r3 and then the first stack word. Nothing is skipped for
            // alignment -- a CFUUIDBytes is sixteen UInt8 fields, so it starts
            // in r1 -- and a reader that skipped r1 would build a UUID out of
            // three of the four words and whatever was in r0.
            const uint32_t uuid = call("_CFUUIDCreateFromUUIDBytes",
                                       {0, words[0], words[1], words[2]}, {words[3]});
            const uint32_t str = call("_CFUUIDCreateString", {0, uuid}, {});
            const uint32_t text = scratch + 0x100;
            const uint32_t got = call("_CFStringGetCString",
                                      {str, text, 64, 0x08000100 /* UTF-8 */}, {});
            std::string spelled;
            for (uint32_t i = 0; got && i < 64; ++i) {
                const char c = static_cast<char>(memory.read<uint8_t>(text + i));
                if (!c) break;
                spelled.push_back(c);
            }
            printf("  bytes in spell \"%s\"\n", spelled.c_str());

            // ...and out by address, which is the other rule: r0 is a slot the
            // caller owns and the CFUUIDRef has shifted along into r1. The
            // guard is the half a wrong answer would be silent about -- a shim
            // that took r0 as the CFUUIDRef and wrote through r1 would put
            // sixteen bytes somewhere the caller never reserved.
            const uint32_t out = scratch + 0x200, guard = out + 16;
            memset(memory.host(out), 0xA5, 64);
            const uint32_t answered = call("_CFUUIDGetUUIDBytes", {out, uuid}, {});
            std::string hex;
            for (uint32_t i = 0; i < 16; ++i) {
                char b[3];
                snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(out + i));
                hex += b;
            }
            bool intact = true;
            for (uint32_t i = 0; i < 32; ++i) {
                if (memory.read<uint8_t>(guard + i) != 0xA5) intact = false;
            }
            printf("  bytes out %s, r0 %s the slot, guard %s\n", hex.c_str(),
                   answered == out ? "is" : "is NOT", intact ? "intact" : "CLOBBERED");

            // A null CFUUIDRef, which is the one case where the slot still has
            // to be written: the caller reads it on the next instruction
            // whatever happened.
            memset(memory.host(out), 0xA5, 64);
            call("_CFUUIDGetUUIDBytes", {out, 0}, {});
            bool zeroed = true;
            for (uint32_t i = 0; i < 16; ++i) {
                if (memory.read<uint8_t>(out + i) != 0) zeroed = false;
            }
            printf("  a null uuid leaves the slot %s\n", zeroed ? "zeroed" : "UNWRITTEN");

            // An NSUUID handed in as a CFUUIDRef, which is what
            // -identifierForVendor answers and what apps of the day passed
            // straight on: the NSUUID's own bytes, and no type assertion.
            {
                using Init = void* (*)(void*, SEL, const uint8_t*);
                void* made = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    (void*)objc_getClass("NSUUID"), sel_registerName("alloc"));
                made = reinterpret_cast<Init>(objc_msgSend)(made, sel_registerName("initWithUUIDBytes:"),
                                                            want);
                memset(memory.host(out), 0xA5, 64);
                call("_CFUUIDGetUUIDBytes", {out, made ? bridge.handleFor(made) : 0}, {});
                std::string ns_hex;
                for (uint32_t i = 0; i < 16; ++i) {
                    char b[3];
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(out + i));
                    ns_hex += b;
                }
                printf("  an NSUUID's bytes out %s\n", ns_hex.c_str());
            }
            return 0;
        }

        if (do_blocks) {
            hdr("guest blocks");
            std::string perr;
            const uint32_t scratch = 0x50040000u;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);

            // The cell __NSConcreteStackBlock is bound to, which the guest's
            // compiler writes into the first word of every literal it builds.
            // Read back out of a bind site rather than asked for: the bridge
            // keeps it privately, and a site holds exactly what it wrote there.
            uint32_t stack_isa = 0;
            for (const auto& imp : loader.imports()) {
                if (imp.symbol == "__NSConcreteStackBlock" && !imp.sites.empty()) {
                    stack_isa = memory.read<uint32_t>(imp.sites.front());
                }
            }
            if (!stack_isa) {
                printf("  this app builds no blocks\n");
                return 1;
            }
            printf("  __NSConcreteStackBlock is %#x\n", stack_isa);

            // A descriptor saying the literal is twenty bytes of header and one
            // captured word, and carrying its own signature -- which is the
            // shape the guest's own blocks have, and the only shape blockFor
            // can build a trampoline from without being told the selector.
            const uint32_t sig = scratch, desc = scratch + 0x40;
            const char* encoding = "v8@?0@\"NSError\"4";
            memcpy(memory.host(sig), encoding, strlen(encoding) + 1);
            memory.write<uint32_t>(desc, 0);
            memory.write<uint32_t>(desc + 4, 24);
            memory.write<uint32_t>(desc + 8, sig);

            // 1 << 30 is BLOCK_HAS_SIGNATURE, 1 << 28 BLOCK_IS_GLOBAL. The
            // invoke is never branched to here -- what is under test is what
            // the wrapper stands for, not what running it does -- so it is the
            // address the app in the crash log had its block's code at, which
            // makes the two readable side by side.
            auto literal = [&](uint32_t at, uint32_t isa, uint32_t flags,
                               uint32_t invoke, uint32_t captured) {
                memory.write<uint32_t>(at, isa);
                memory.write<uint32_t>(at + 4, flags);
                memory.write<uint32_t>(at + 8, 0);
                memory.write<uint32_t>(at + 12, invoke);
                memory.write<uint32_t>(at + 16, desc);
                memory.write<uint32_t>(at + 20, captured);
            };
            const uint32_t kHasSignature = 1u << 30, kIsGlobal = 1u << 28;

            // The frame the crash happened in: the first call-stack slice, the
            // one every callback that arrives while the guest is idle is
            // given. A completion handler built early in such a callback lands
            // within a few dozen bytes of its top.
            //
            // Taken from the layout rather than written down. It was a literal
            // -- 0x3000ffac, which was a few dozen bytes under a 64 KB slice's
            // top when slices were 64 KB and the region began at 0x30000000 --
            // and it survived the slice growing to a megabyte by accident,
            // because the address stayed inside the mapping. It did not
            // survive the region moving under the main stack: the probe
            // faulted on its first write. See kCallStackTop.
            const uint32_t frame = ios32::callSlotTop(0) - 0x54;
            literal(frame, stack_isa, kHasSignature, 0x25361, 0x1111);
            void* w1 = bridge.blockFor(frame, nullptr);
            uint32_t body1 = bridge.guestBlockBody(w1);
            printf("  handler at %#x captured %#x, body %#x, on the heap %s\n",
                   frame, 0x1111, body1,
                   body1 >= ios32::kGuestHeapBase &&
                           body1 < ios32::kGuestHeapBase + ios32::kGuestHeapSize
                       ? "yes" : "no");

            // The next callback down the same slice, which is what took twelve
            // milliseconds to arrive on the phone.
            memset(memory.host(frame), 0xA5, 64);
            printf("  frame reused: literal now %#x, body still %#x\n",
                   memory.read<uint32_t>(frame + 20), memory.read<uint32_t>(body1 + 20));

            // The same call site again, with something else captured. Two
            // live blocks, not one block twice: a guest can build a
            // sheet's actions in a loop, one invoke and a different
            // capture each time round, and both UIAlertActions used to stand
            // for the last block built.
            literal(frame, stack_isa, kHasSignature, 0x25361, 0x2222);
            void* w2 = bridge.blockFor(frame, nullptr);
            const uint32_t body2 = bridge.guestBlockBody(w2);
            printf("  wrapped again: same wrapper %s, same body %s, "
                   "second body holds %#x, first body still holds %#x\n",
                   w1 == w2 ? "yes" : "no", body2 == body1 ? "yes" : "no",
                   memory.read<uint32_t>(body2 + 20),
                   memory.read<uint32_t>(body1 + 20));

            // ...and it is bounded. A site that hands a block over every frame
            // would otherwise cost a closure and a copy sixty times a second,
            // so past the bound the wrappers are shared again.
            void* last = w2;
            uint32_t shared_after = 0;
            for (uint32_t i = 0; i < 64; ++i) {
                literal(frame, stack_isa, kHasSignature, 0x25361, 0x6000 + i);
                void* w = bridge.blockFor(frame, nullptr);
                if (w == last && !shared_after) shared_after = i + 3;
                last = w;
            }
            printf("  wrappers per site: shared again after %u\n", shared_after);

            // A different block at the same address, which is what a frame
            // handed to somebody else looks like. The first one's holder must
            // not notice.
            literal(frame, stack_isa, kHasSignature, 0x25599, 0x3333);
            void* w3 = bridge.blockFor(frame, nullptr);
            uint32_t body3 = bridge.guestBlockBody(w3);
            printf("  another block there: new wrapper %s, body %#x holds %#x, "
                   "first body still holds %#x\n",
                   w3 != w1 ? "yes" : "no", body3, memory.read<uint32_t>(body3 + 20),
                   memory.read<uint32_t>(body1 + 20));

            // Neither of these is in a frame: one says so in its flags, the
            // other is not a block the guest's compiler built at all. Copying
            // either would spend the heap on memory nothing reuses.
            const uint32_t global_at = scratch + 0x100, other_at = scratch + 0x140;
            literal(global_at, stack_isa, kHasSignature | kIsGlobal, 0x25361, 0x4444);
            literal(other_at, stack_isa + 4, kHasSignature, 0x25361, 0x5555);
            printf("  marked global: body %#x, wrapped where it lies %s\n",
                   bridge.guestBlockBody(bridge.blockFor(global_at, nullptr)),
                   bridge.guestBlockBody(bridge.blockFor(global_at, nullptr)) == global_at
                       ? "yes" : "no");
            printf("  another isa: body %#x, wrapped where it lies %s\n",
                   bridge.guestBlockBody(bridge.blockFor(other_at, nullptr)),
                   bridge.guestBlockBody(bridge.blockFor(other_at, nullptr)) == other_at
                       ? "yes" : "no");

            // A literal a runtime built rather than a compiler: MonoTouch's
            // BlockLiteral takes its isa from Class.GetHandle("__NSStackBlock"),
            // which is the class's handle and not the bound cell. It is in a
            // frame all the same, and copied like one -- an animation
            // completion read its GC handle out of a reused frame otherwise.
            // Twenty-eight bytes, the two handles after the header.
            const uint32_t mono_frame = ios32::callSlotTop(0) - 0x120;
            const uint32_t stack_class =
                bridge.handleFor((void*)objc_getClass("__NSStackBlock"));
            literal(mono_frame, stack_class, kHasSignature, 0x1fbf28, 0x7777);
            memory.write<uint32_t>(desc + 4, 28);
            memory.write<uint32_t>(mono_frame + 24, 0);
            const uint32_t mono_body =
                bridge.guestBlockBody(bridge.blockFor(mono_frame, nullptr));
            printf("  a runtime's literal: a block %s, body %#x, copied %s, holds %#x\n",
                   bridge.isGuestBlockLiteral(mono_frame) ? "yes" : "no", mono_body,
                   mono_body != mono_frame ? "yes" : "no",
                   mono_body ? memory.read<uint32_t>(mono_body + 20) : 0);
            // And the class's own handle is not a literal, though it reads as
            // its class.
            printf("  the class handle itself a block: %s\n",
                   bridge.isGuestBlockLiteral(stack_class) ? "yes" : "no");
            memory.write<uint32_t>(desc + 4, 24);
            return 0;
        }

        if (do_excl) {
            hdr("exclusive monitor");
            const uint32_t scratch = 0x50040000u;
            std::string perr;
            if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 4096);
            const uint32_t word = scratch + 0x40, other = scratch + 0x80;

            // The instructions are the app's own, found by walking the code
            // map. Nothing here is assembled by this file: an LDREX/STREX pair
            // written for the test would be a fixture built out of this
            // project's own lowering, and the lowering is one of the things
            // under test.
            uint32_t ldrex_pc = 0, strex_pc = 0;
            const Record* code = img.code();
            const uint32_t* pcmap = img.pcmap();
            const Record* lp = nullptr;
            const Record* sp = nullptr;
            for (uint32_t i = 0; i < img.header().n_pcmap; ++i) {
                uint32_t idx = pcmap[i];
                if (idx == kNoRecord || idx >= img.header().n_code) continue;
                uint32_t pc = img.header().pcmap_base + i * 2;
                // Distinct operand registers, because the probe sets each
                // of them: `strex r1, r1, [r1]` is a real encoding and the
                // app's first one, and setting its address through the same
                // register that carries its value tests nothing.
                const Record& c = code[idx];
                if (!lp && c.op == OP_LDREX && c.rd != c.rn) { lp = &c; ldrex_pc = pc; }
                if (!sp && c.op == OP_STREX && c.rd != c.rm && c.rd != c.rn &&
                    c.rm != c.rn) { sp = &c; strex_pc = pc; }
                if (lp && sp) break;
            }
            if (!lp || !sp) {
                printf("  this app has no ldrex/strex of its own\n");
                return 0;
            }
            const Record& li = *lp;
            const Record& si = *sp;
            printf("  ldrex r%u, [r%u] at %#x; strex r%u, r%u, [r%u] at %#x\n",
                   li.rd, li.rn, ldrex_pc, si.rd, si.rm, si.rn, strex_pc);

            // One interpreter per guest thread is what the emulator already
            // does; this probe is two of them over one address space, which is
            // the arrangement the monitor exists for.
            auto mkprobe = [&]() {
                auto p = std::make_unique<Interpreter>(img, memory, loader);
                p->cpu().sp() = scratch + 4096 - 64;
                return p;
            };
            auto ldrex = [&](Interpreter& p, uint32_t at) {
                p.cpu().r[li.rn] = at;
                p.stepOne(ldrex_pc);
                return p.cpu().r[li.rd];
            };
            auto strex = [&](Interpreter& p, uint32_t at, uint32_t v) {
                p.cpu().r[si.rn] = at;
                p.cpu().r[si.rm] = v;
                p.stepOne(strex_pc);
                return p.cpu().r[si.rd];  // 0 succeeded, 1 refused
            };

            auto one = mkprobe();
            memory.write<uint32_t>(word, 0x11111111);
            uint32_t got = ldrex(*one, word);
            uint32_t st = strex(*one, word, 0x22222222);
            printf("  undisturbed: read %08x, strex %s, memory %08x\n", got,
                   st == 0 ? "took" : "refused", memory.read<uint32_t>(word));

            memory.write<uint32_t>(word, 0x11111111);
            ldrex(*one, word);
            memory.write<uint32_t>(word, 0x33333333);  // somebody else got there
            st = strex(*one, word, 0x22222222);
            printf("  written under it: strex %s, memory %08x\n",
                   st == 0 ? "took" : "refused", memory.read<uint32_t>(word));

            memory.write<uint32_t>(word, 0x11111111);
            st = strex(*one, word, 0x44444444);
            printf("  with no reservation: strex %s, memory %08x\n",
                   st == 0 ? "took" : "refused", memory.read<uint32_t>(word));

            memory.write<uint32_t>(word, 0x11111111);
            memory.write<uint32_t>(other, 0x11111111);
            ldrex(*one, other);
            st = strex(*one, word, 0x55555555);
            printf("  reserved elsewhere: strex %s, memory %08x\n",
                   st == 0 ? "took" : "refused", memory.read<uint32_t>(word));

            // Two guest threads on two host threads, incrementing one word the
            // only way a guest can: read it exclusively, add one, store it
            // conditionally, and go round again when the store is refused. Any
            // lost increment is two threads that both believed they held the
            // word -- the failure the old unconditional STREX guaranteed, and
            // the reason it could not be left alone.
            //
            // The records are stepped once on this thread first: the first
            // execution of a swept record writes a byte back into the shared
            // IR, and that write is not the monitor's business.
            constexpr uint32_t kEach = 200000;
            memory.write<uint32_t>(word, 0);
            // Both threads start together, and the count is what it is because
            // of that. Without the barrier this ran twenty thousand increments
            // and finished before the second thread had been scheduled at all
            // -- a correct answer arrived at with no contention, which proves
            // nothing and reads exactly like proof. Measured: on a loaded
            // machine, zero refused stores.
            std::atomic<int> ready{0};
            auto worker = [&](Interpreter* p, uint32_t* retries) {
                // Every host thread that runs guest code arms its own
                // alternate signal stack; see armFaultStack. Nothing here can
                // fault, and it is done anyway because this probe is the one
                // place in the tree that starts a second such thread by hand.
                armFaultStack();
                ++ready;
                while (ready.load() < 2) std::this_thread::yield();
                for (uint32_t n = 0; n < kEach; ++n) {
                    // Bounded, which matters more than it looks. A STREX that
                    // can never succeed turns this into a spin at a full core
                    // that no timeout in the test runner reaches: a first cut
                    // of this probe picked `strex r1, r1, [r1]` -- a real
                    // encoding, and the app's first -- so the address was
                    // overwritten by the value and every store was refused,
                    // and two of them were still running at 195% an hour
                    // later. A regression here has to fail the suite, not
                    // hang it, so it gives up and lets the totals report the
                    // shortfall.
                    constexpr uint32_t kGiveUp = 1u << 20;
                    uint32_t tries = 0;
                    for (; tries < kGiveUp; ++tries) {
                        uint32_t v = ldrex(*p, word);
                        if (strex(*p, word, v + 1) == 0) break;
                        ++*retries;
                    }
                    if (tries == kGiveUp) break;
                }
            };
            auto a = mkprobe(), b = mkprobe();
            uint32_t ra = 0, rb = 0;
            std::thread tb([&] { worker(b.get(), &rb); });
            worker(a.get(), &ra);
            tb.join();
            printf("  two host threads, %u increments each: word %u, wanted "
                   "%u, %u stores refused\n",
                   kEach, memory.read<uint32_t>(word), kEach * 2, ra + rb);
            return 0;
        }

        if (do_ehcatch) {
            hdr("C++ catch of a thrown pointer");
            // Which handler takes a thrown pointer, asked the way a guest asks
            // it: __cxa_allocate_exception, __cxa_throw, and a frame on the
            // chain whose personality slot holds this side's trap and whose
            // exception table is written here byte by byte.
            //
            // Two things are being asked, and a guest needs both at once. The
            // first is where a table's type entries point. A program built
            // without position-independent code stores each catch's type_info
            // address outright (encoding 0x00), and one built with it stores
            // the distance from the entry to a pointer to the type_info
            // (indirect|pcrel|sdata4, 0x9b); read as the second, the first
            // names an address that is nothing at all. The second is the
            // conversion table for pointers: a J2ME port throws every Java
            // exception as a pointer to the most derived class and catches it
            // as a pointer to Throwable.
            //
            // Two frames, so that a catch which does not apply has somewhere
            // to go: the inner one holds the typed catch under test and the
            // outer one a `catch (...)`. "passed" below is the outer frame
            // taking it, which is what a refusal by the language looks like --
            // and is not the same thing as this side refusing to decide,
            // which stops the throw and is printed as the reason it gave.
            uint32_t pers_trap = 0;
            for (const auto& imp : loader.imports())
                if (imp.symbol == "___gxx_personality_sj0") pers_trap = imp.trap_addr;
            if (!pers_trap) {
                printf("  this app does not import the C++ personality routine\n");
                return 0;
            }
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
            auto call = [&](const char* sym, std::initializer_list<uint32_t> args,
                            std::string* why) {
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                uint32_t n = 0;
                for (uint32_t v : args) probe.cpu().r[n++] = v;
                std::string werr;
                const bool ok = bridge.libc().call(sym, probe, bridge, &werr);
                if (why) *why = werr;
                return ok;
            };

            // The type_infos. A kind is its vptr and nothing else, so four
            // words nobody else points at are four kinds once the bridge is
            // told which is which; the fifth is a vptr of no kind, which is
            // what `void`'s fundamental type_info has as far as this side has
            // learned.
            const uint32_t vptrs = kScratch + 0x100;
            enum { kClass = 0, kSi = 1, kVmi = 2, kPointer = 3, kOther = 5 };
            auto vptr = [&](int kind) { return vptrs + kind * 16; };
            for (int k = kClass; k <= kPointer; ++k)
                bridge.libc().setRttiVptrForProbe(bridge, k, vptr(k));
            uint32_t names = kScratch + 0x400, infos = kScratch + 0x800;
            auto info = [&](int kind, const char* name,
                            std::initializer_list<uint32_t> rest) {
                const uint32_t at = infos, name_at = names;
                memcpy(memory.host(name_at), name, strlen(name) + 1);
                names += 16;
                memory.write<uint32_t>(at, vptr(kind));
                memory.write<uint32_t>(at + 4, name_at);
                uint32_t off = 8;
                for (uint32_t v : rest) { memory.write<uint32_t>(at + off, v); off += 4; }
                infos += 0x40;
                return at;
            };
            // struct A {}; struct X {}; struct B : A {}; struct C : X, A {};
            // struct U {}; -- with A eight bytes into a C, so that a C* caught
            // as an A* has to come out moved.
            constexpr uint32_t kPublic = 2, kConst = 1, kAInC = 8;
            const uint32_t tA = info(kClass, "1A", {});
            const uint32_t tX = info(kClass, "1X", {});
            const uint32_t tU = info(kClass, "1U", {});
            const uint32_t tB = info(kSi, "1B", {tA});
            const uint32_t tC = info(kVmi, "1C", {0, 2, tX, kPublic,
                                                  tA, (kAInC << 8) | kPublic});
            const uint32_t tVoid = info(kOther, "v", {});
            const uint32_t tPA = info(kPointer, "P1A", {0, tA});
            const uint32_t tPB = info(kPointer, "P1B", {0, tB});
            const uint32_t tPC = info(kPointer, "P1C", {0, tC});
            const uint32_t tPU = info(kPointer, "P1U", {0, tU});
            const uint32_t tPKA = info(kPointer, "PK1A", {kConst, tA});
            const uint32_t tPv = info(kPointer, "Pv", {0, tVoid});
            const uint32_t tPPA = info(kPointer, "PP1A", {0, tPA});
            const uint32_t tPPB = info(kPointer, "PP1B", {0, tPB});
            const uint32_t tPPKA = info(kPointer, "PPK1A", {0, tPKA});
            const uint32_t tPKPKA = info(kPointer, "PKPK1A", {kConst, tPKA});

            // One table shape for both frames: no landing-pad base, one call
            // site whose landing pad is kPad and whose action is the first
            // record, one record saying "filter 1, and nothing after it", and
            // a type table of the one entry filter 1 names. The entry is the
            // four bytes just below the table's base, which is sixteen bytes
            // in; the offset to the base is counted from the byte after
            // itself.
            constexpr uint32_t kPad = 4;
            const uint32_t slot_of = 12;
            auto table = [&](uint32_t at, uint8_t enc, uint32_t entry) {
                const uint8_t head[12] = {0xff, enc, 13, 0x03, 2,
                                          kPad, 1,   // call site 1
                                          1, 0,      // action 1: filter 1, end
                                          0, 0, 0};
                memcpy(memory.host(at), head, sizeof head);
                memory.write<uint32_t>(at + slot_of, entry);
            };
            const uint32_t outer_fc = kScratch + 0x2000, inner_fc = kScratch + 0x2100;
            const uint32_t outer_lsda = kScratch + 0x3000, inner_lsda = kScratch + 0x3100;
            const uint32_t indirect = kScratch + 0x3200;   // the pointer 0x9b goes through
            const uint32_t landing = kScratch + 0x4000;
            const uint32_t base = bridge.libc().sjljTop();
            auto push = [&](uint32_t fc, uint32_t lsda) {
                memset(memory.host(fc), 0, 44);
                memory.write<uint32_t>(fc + 4, 1);            // parked on call site 1
                memory.write<uint32_t>(fc + 24, pers_trap);
                memory.write<uint32_t>(fc + 28, lsda);
                memory.write<uint32_t>(fc + 32, sp);          // the jmp_buf: fp, pc, sp
                memory.write<uint32_t>(fc + 36, landing);
                memory.write<uint32_t>(fc + 40, sp);
                call("__Unwind_SjLj_Register", {fc}, nullptr);
            };

            // One throw. `value` is the pointer thrown, `have` its type and
            // `want` the type the inner frame's catch names, written into a
            // table of encoding `enc`.
            auto thrown = [&](const char* what, uint32_t value, uint32_t have,
                              uint32_t want, uint8_t enc) {
                table(outer_lsda, 0x00, 0);                // catch (...)
                uint32_t entry = want;
                if (enc & 0x80) {
                    memory.write<uint32_t>(indirect, want);
                    entry = indirect - (inner_lsda + slot_of);
                }
                table(inner_lsda, enc, entry);
                push(outer_fc, outer_lsda);
                push(inner_fc, inner_lsda);
                std::string why;
                call("___cxa_allocate_exception", {4}, nullptr);
                const uint32_t obj = probe.cpu().r[0];
                memory.write<uint32_t>(obj, value);
                printf("  %-46s ", what);
                if (!call("___cxa_throw", {obj, have, 0}, &why)) {
                    printf("refused: %s\n", why.c_str());
                } else {
                    // Where it landed is the chain's new head, and what the
                    // frame was left holding is what its landing pad reads:
                    // the exception, the filter that matched, and the pad.
                    const uint32_t fc = bridge.libc().sjljTop();
                    const uint32_t exc = memory.read<uint32_t>(fc + 8);
                    const uint32_t filter = memory.read<uint32_t>(fc + 12);
                    const uint32_t pad = memory.read<uint32_t>(fc + 4);
                    // The handler's own view of what was thrown, which is the
                    // only thing a `catch (A* a)` ever sees of it.
                    call("___cxa_begin_catch", {exc}, nullptr);
                    const uint32_t got = probe.cpu().r[0];
                    call("___cxa_end_catch", {}, nullptr);
                    if (fc == inner_fc && got == 0 && value != 0)
                        printf("caught as null");
                    else if (fc == inner_fc)
                        printf("caught %+d", static_cast<int32_t>(got - value));
                    else if (fc == outer_fc)
                        printf("passed");
                    else
                        printf("landed at %#x", fc);
                    printf(", filter %u pad %u\n", filter, pad);
                }
                // Whichever frame has it, or neither: the outer one's link is
                // the chain as it was found.
                call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
            };
            const uint32_t object = kScratch + 0x9000;
            thrown("B* by A*, absolute entry (0x00)", object, tPB, tPA, 0x00);
            thrown("B* by A*, indirect pc-relative entry (0x9b)", object, tPB, tPA, 0x9b);
            thrown("B* by B*, absolute entry", object, tPB, tPB, 0x00);
            thrown("C* by A*, a base eight bytes in", object, tPC, tPA, 0x00);
            thrown("A* by B*", object, tPA, tPB, 0x00);
            thrown("B* by U*", object, tPB, tPU, 0x00);
            thrown("B* by const A*", object, tPB, tPKA, 0x00);
            thrown("const A* by A*", object, tPKA, tPA, 0x00);
            thrown("B* by void*", object, tPB, tPv, 0x00);
            thrown("B** by A**", object, tPPB, tPPA, 0x00);
            thrown("A** by const A* const*", object, tPPA, tPKPKA, 0x00);
            thrown("A** by const A**", object, tPPA, tPPKA, 0x00);
            thrown("a null C* by A*", 0, tPC, tPA, 0x00);
            thrown("an entry relative to the data segment (0x30)", object, tPB, tPA, 0x30);
            // The records this side builds for the guest: the type_infos of
            // the fundamental types and of pointers to them are libstdc++'s,
            // so a guest imports them, and it imports the vtable they point
            // at only when it has a type_info of that kind of its own. The
            // staged app has no pointer type_info, as a program that throws a
            // string literal and catches a `void*` has none; these are that
            // program's throws. The kinds the loop above named are the
            // probe's own records' and say nothing of these.
            {
                const uint32_t rPc = bridge.cxxRuntimeSymbol("__ZTIPc");
                const uint32_t rPKc = bridge.cxxRuntimeSymbol("__ZTIPKc");
                const uint32_t rPv = bridge.cxxRuntimeSymbol("__ZTIPv");
                const uint32_t rInt = bridge.cxxRuntimeSymbol("__ZTIi");
                thrown("the runtime's char* by its void*", object, rPc, rPv, 0x00);
                thrown("the runtime's char* by const char*", object, rPc, rPKc, 0x00);
                thrown("the runtime's const char* by char*", object, rPKc, rPc, 0x00);
                thrown("a class B by the runtime's const char*", object, tB, rPKc, 0x00);
                thrown("the runtime's int by a class A", object, rInt, tA, 0x00);
                thrown("the runtime's int by its char*", object, rInt, rPc, 0x00);
                thrown("the runtime's int by int", object, rInt, rInt, 0x00);
            }
            // An exception specification: `void f() throw(A, B)`. The inner
            // frame's one action is filter -1, which names the list that
            // begins at the type table's base -- type-table indices, a zero
            // after the last -- and the types are the entries below the base,
            // as a catch's are. Allowed, the throw goes on to the outer
            // frame's catch (...), "passed"; not allowed, a device calls
            // std::unexpected in that frame and this side says so.
            {
                constexpr uint32_t kBase = 24;
                auto spec_table = [&](uint32_t at, std::initializer_list<uint32_t> types) {
                    const uint8_t head[9] = {0xff, 0x00, kBase - 3, 0x03, 2,
                                             kPad, 1,     // call site 1
                                             0x7f, 0};    // action 1: filter -1, end
                    memset(memory.host(at), 0, 40);
                    memcpy(memory.host(at), head, sizeof head);
                    uint32_t i = 0;
                    for (uint32_t t : types) {
                        ++i;
                        memory.write<uint32_t>(at + kBase - 4 * i, t);
                        memory.write<uint8_t>(at + kBase + i - 1, static_cast<uint8_t>(i));
                    }
                };
                auto landed = [&](const char* what, bool went, const std::string& why) {
                    const uint32_t fc = bridge.libc().sjljTop();
                    printf("  %-46s %s\n", what,
                           !went ? ("refused: " + why).c_str()
                           : fc == outer_fc ? "passed"
                           : fc == inner_fc ? "stopped in the frame" : "landed elsewhere");
                    if (went) {
                        call("___cxa_begin_catch", {memory.read<uint32_t>(fc + 8)}, nullptr);
                        call("___cxa_end_catch", {}, nullptr);
                    }
                    call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
                };
                auto through = [&](const char* what, uint32_t have,
                                   std::initializer_list<uint32_t> types) {
                    table(outer_lsda, 0x00, 0);            // catch (...)
                    spec_table(inner_lsda, types);
                    push(outer_fc, outer_lsda);
                    push(inner_fc, inner_lsda);
                    std::string why;
                    call("___cxa_allocate_exception", {4}, nullptr);
                    const uint32_t obj = probe.cpu().r[0];
                    memory.write<uint32_t>(obj, object);
                    const bool went = call("___cxa_throw", {obj, have, 0}, &why);
                    landed(what, went, why);
                };
                through("a B through throw(B)", tB, {tB});
                through("a B through throw(A), its base", tB, {tA});
                through("a B through throw(U, A)", tB, {tU, tA});
                through("a B* through throw(void*)", tPB, {tPv});
                through("a B through throw(U)", tB, {tU});
                through("a B through throw()", tB, {});
                // An Objective-C exception has no C++ type to look up: any
                // list that is not empty lets it through.
                const uint32_t foreign = bridge.handleFor((void*)CFSTR("Ios32ProbeThroughSpec"));
                auto objc_through = [&](const char* what,
                                        std::initializer_list<uint32_t> types) {
                    table(outer_lsda, 0x00, 0);
                    spec_table(inner_lsda, types);
                    push(outer_fc, outer_lsda);
                    push(inner_fc, inner_lsda);
                    std::string why;
                    const bool went = call("_objc_exception_throw", {foreign}, &why);
                    landed(what, went, why);
                };
                objc_through("an @throw through throw(U)", {tU});
                objc_through("an @throw through throw()", {});
            }
            // And +[NSException raise:format:], sent by the guest and answered
            // by this side's own hand-written arm: offered to the frame's
            // catch as a framework's raise is, rather than reported as a send
            // that failed.
            {
                table(outer_lsda, 0x00, 0);  // @catch (...)
                push(outer_fc, outer_lsda);
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().r[0] = bridge.handleFor((void*)objc_getClass("NSException"));
                probe.cpu().r[1] = bridge.guestSelector("raise:format:");
                probe.cpu().r[2] = bridge.handleFor((void*)CFSTR("Ios32ProbeRaise"));
                probe.cpu().r[3] = bridge.handleFor((void*)CFSTR("a raise the guest catches"));
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                BridgeResult br = bridge.dispatch(probe, send);
                const uint32_t fc = bridge.libc().sjljTop();
                std::string reason = "-";
                if (br.handled && fc == outer_fc) {
                    call("_objc_begin_catch", {memory.read<uint32_t>(fc + 8)}, nullptr);
                    if (void* e = bridge.objectFor(probe.cpu().r[0])) {
                        if (CFStringRef s = (CFStringRef)reinterpret_cast<void* (*)(void*, SEL)>(
                                objc_msgSend)(e, sel_registerName("reason"))) {
                            char buf[64] = {0};
                            CFStringGetCString(s, buf, sizeof buf, kCFStringEncodingUTF8);
                            reason = buf;
                        }
                    }
                    call("_objc_end_catch", {}, nullptr);
                }
                printf("  %-46s %s, reason \"%s\"\n", "raise:format: by @catch (...)",
                       !br.handled ? ("refused: " + br.error).c_str()
                       : fc == outer_fc ? "caught" : "landed elsewhere",
                       reason.c_str());
                call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
            }
            // And a selector the host object has no method for. A device sends
            // it -doesNotRecognizeSelector:, which raises
            // NSInvalidArgumentException, and a guest of this era catches that
            // as readily as its own raise: offered to the frame's catch, with
            // the device's name and reason. With no frame to take it, refused
            // as it always was. Then -doesNotRecognizeSelector: sent by the
            // guest itself, as an abstract method's body sends it, which
            // raises the same.
            {
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                void* plain = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    (void*)objc_getClass("NSObject"), sel_registerName("new"));
                const uint32_t handle = bridge.handleFor(plain);
                char handle_text[16];
                snprintf(handle_text, sizeof handle_text, "0x%x", handle);
                // An NSString's characters, with the receiver's handle spelled
                // as <handle> so that the line reads the same on every run.
                auto text = [&](void* e, const char* sel) {
                    std::string out = "-";
                    if (CFStringRef s = (CFStringRef)reinterpret_cast<void* (*)(void*, SEL)>(
                            objc_msgSend)(e, sel_registerName(sel))) {
                        char buf[160] = {0};
                        CFStringGetCString(s, buf, sizeof buf, kCFStringEncodingUTF8);
                        out = buf;
                    }
                    const size_t at = out.find(handle_text);
                    if (at != std::string::npos &&
                        at + strlen(handle_text) == out.size())
                        out = out.substr(0, at) + "<handle>";
                    return out;
                };
                auto unrecognized = [&](const char* what, bool framed, const char* sel,
                                        uint32_t arg) {
                    if (framed) {
                        table(outer_lsda, 0x00, 0);  // @catch (...)
                        push(outer_fc, outer_lsda);
                    }
                    const uint32_t before = bridge.libc().sjljTop();
                    for (uint32_t& r : probe.cpu().r) r = 0;
                    probe.cpu().r[0] = handle;
                    probe.cpu().r[1] = bridge.guestSelector(sel);
                    probe.cpu().r[2] = arg;
                    probe.cpu().sp() = sp;
                    probe.cpu().lr() = kReturnSentinel;
                    BridgeResult br = bridge.dispatch(probe, send);
                    const uint32_t fc = bridge.libc().sjljTop();
                    std::string said;
                    if (!br.handled) {
                        said = "refused: " + br.error;
                    } else if (framed && fc == outer_fc) {
                        call("_objc_begin_catch", {memory.read<uint32_t>(fc + 8)}, nullptr);
                        void* e = bridge.objectFor(probe.cpu().r[0]);
                        said = e ? "caught " + text(e, "name") + ", reason \"" +
                                       text(e, "reason") + "\""
                                 : "caught nothing";
                        call("_objc_end_catch", {}, nullptr);
                    } else {
                        said = fc == before ? "answered" : "landed elsewhere";
                    }
                    printf("  %-46s %s\n", what, said.c_str());
                    if (framed) call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
                };
                unrecognized("an unknown selector by @catch (...)", true,
                             "ios32ProbeNoSuchSelector", 0);
                unrecognized("an unknown selector with no frame", false,
                             "ios32ProbeNoSuchSelector", 0);
                unrecognized("-doesNotRecognizeSelector: by @catch (...)", true,
                             "doesNotRecognizeSelector:",
                             bridge.guestSelector("ios32ProbeNoSuchSelector"));
            }
            // An Objective-C exception met by a C++ `catch (...)`. To the C++
            // runtime it is a foreign exception -- one it did not make, with
            // no header of its own in front -- and the runtime's calls each
            // have an answer for one: __cxa_begin_catch records it and
            // answers null, __cxa_current_exception_type has no type to name,
            // __cxa_end_catch deletes it and __cxa_rethrow sends it on. The
            // object is thrown here as a guest's own @throw is, at frames
            // whose routine is the C++ one and whose table is a catch-all.
            {
                const uint32_t thrown_obj = bridge.handleFor((void*)CFSTR("Ios32ProbeThrown"));
                auto raise = [&](bool two_frames) -> uint32_t {
                    table(outer_lsda, 0x00, 0);  // catch (...)
                    table(inner_lsda, 0x00, 0);  // catch (...)
                    push(outer_fc, outer_lsda);
                    if (two_frames) push(inner_fc, inner_lsda);
                    std::string why;
                    if (!call("_objc_exception_throw", {thrown_obj}, &why)) {
                        printf("  the throw was refused: %s\n", why.c_str());
                        return 0;
                    }
                    return bridge.libc().sjljTop();
                };
                // What a call answered, or why it was refused.
                auto answer = [&](const char* sym, std::initializer_list<uint32_t> args) {
                    std::string why;
                    probe.cpu().r[0] = 0xDEADBEEF;
                    if (!call(sym, args, &why)) return "refused: " + why;
                    char buf[32];
                    snprintf(buf, sizeof buf, "%#x", probe.cpu().r[0]);
                    return std::string(buf);
                };
                // One frame: caught, asked about, left.
                {
                    const uint32_t fc = raise(false);
                    const uint32_t exc = fc ? memory.read<uint32_t>(fc + 8) : 0;
                    printf("  %-46s %s\n", "an @throw by catch (...)",
                           fc == outer_fc ? "caught" : "not caught");
                    printf("  %-46s %s\n", "...__cxa_get_exception_ptr",
                           answer("___cxa_get_exception_ptr", {exc}).c_str());
                    printf("  %-46s %s\n", "...__cxa_begin_catch",
                           answer("___cxa_begin_catch", {exc}).c_str());
                    printf("  %-46s %s\n", "...__cxa_current_exception_type",
                           answer("___cxa_current_exception_type", {}).c_str());
                    // std::current_exception, through the caller's room.
                    {
                        const uint32_t out = kScratch + 0x9100;
                        memory.write<uint32_t>(out, 0x55555555u);
                        std::string why;
                        const bool ok = call("__ZSt17current_exceptionv", {out}, &why);
                        printf("  %-46s %s\n", "...std::current_exception holds",
                               ok ? (memory.read<uint32_t>(out) ? "something" : "nothing")
                                  : ("refused: " + why).c_str());
                    }
                    printf("  %-46s %s\n", "...__cxa_end_catch",
                           answer("___cxa_end_catch", {}).c_str());
                    // Nothing is being handled afterwards: a rethrow says so.
                    printf("  %-46s %s\n", "...and then a rethrow",
                           answer("___cxa_rethrow", {}).c_str());
                    call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
                }
                // Two frames: the inner handler rethrows and the outer one
                // has the same exception, object and all.
                {
                    const uint32_t fc = raise(true);
                    const uint32_t exc = fc ? memory.read<uint32_t>(fc + 8) : 0;
                    call("___cxa_begin_catch", {exc}, nullptr);
                    // The handler's own code is covered by no call site of
                    // its frame, and says so before each call it makes.
                    memory.write<uint32_t>(inner_fc + 4, 0);
                    std::string why;
                    const bool went = call("___cxa_rethrow", {}, &why);
                    const uint32_t fc2 = bridge.libc().sjljTop();
                    const uint32_t exc2 = went && fc2 == outer_fc ? memory.read<uint32_t>(fc2 + 8) : 0;
                    printf("  %-46s %s\n", "rethrown from the inner catch (...)",
                           !went ? ("refused: " + why).c_str()
                           : fc == inner_fc && fc2 == outer_fc && exc2 == exc &&
                                   memory.read<uint32_t>(exc2 + 20) == thrown_obj
                               ? "the outer one has it, object and all" : "lost");
                    printf("  %-46s %s\n", "...which catches and leaves it",
                           (answer("___cxa_begin_catch", {exc2}) + ", " +
                            answer("___cxa_end_catch", {})).c_str());
                    printf("  %-46s %s\n", "...after which nothing is handled",
                           answer("___cxa_rethrow", {}).c_str());
                    call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
                }
                // Inside another handler it is still refused, as the runtime
                // ends a program there: a C++ exception is caught and held,
                // and the Objective-C one arrives at a catch-all within it.
                {
                    table(outer_lsda, 0x00, 0);
                    push(outer_fc, outer_lsda);
                    call("___cxa_allocate_exception", {4}, nullptr);
                    const uint32_t obj = probe.cpu().r[0];
                    memory.write<uint32_t>(obj, object);
                    call("___cxa_throw", {obj, tPB, 0}, nullptr);
                    const uint32_t held = memory.read<uint32_t>(bridge.libc().sjljTop() + 8);
                    call("___cxa_begin_catch", {held}, nullptr);
                    call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
                    const uint32_t fc = raise(false);
                    const uint32_t exc = fc ? memory.read<uint32_t>(fc + 8) : 0;
                    printf("  %-46s %s\n", "inside another handler",
                           answer("___cxa_begin_catch", {exc}).c_str());
                    // The C++ one is still the one being handled, and leaves.
                    printf("  %-46s %s\n", "...whose own exception is still handled",
                           (answer("___cxa_current_exception_type", {}) ==
                                answer("___cxa_current_exception_type", {}) &&
                            probe.cpu().r[0] == tPB)
                               ? "yes" : "NO");
                    call("___cxa_end_catch", {}, nullptr);
                    call("__Unwind_SjLj_Unregister", {outer_fc}, nullptr);
                }
            }
            printf("  head at the end                                %s\n",
                   bridge.libc().sjljTop() == base ? "where it was" : "moved");
            return 0;
        }

        if (do_sjlj) {
            hdr("SjLj chain");
            // The setjmp/longjmp exception chain, driven through both doors it
            // can be reached by.
            //
            // There are two now. It has always been reachable through
            // ObjCBridge::dispatch, which is where the interpreter stops when
            // it lands on an import trap; since the pair became 100% of what a
            // Unity guest traps for, the interpreter also answers them inside
            // its own loop and never stops at all (Interpreter::fastImport).
            // Those two must be the same answer over the same storage, and
            // "the same storage" is the whole of what could go wrong: a second
            // copy of the chain head is an app whose first thrown exception
            // unwinds into a frame that was never its own.
            //
            // So every question below is asked twice -- once with the loop
            // answering, once with the bridge -- and the chain is read back
            // out of guest memory and out of LibcBridge in between. Nothing
            // here is a fixture: the trap addresses are the app's own imports,
            // the frames are pushed by the same call the guest makes, and the
            // raise at the end is the real raise driver walking the real list.
            //
            // IOS32_SJLJ_FAST=0 sends the pair the long way round instead, and
            // the test runs this whole probe both ways: every line but the
            // count of traps that stopped has to be identical.
            uint32_t reg_idx = UINT32_MAX, unreg_idx = UINT32_MAX,
                     other_idx = UINT32_MAX;
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                const std::string& s = loader.imports()[i].symbol;
                if (s == "__Unwind_SjLj_Register") reg_idx = (uint32_t)i;
                if (s == "__Unwind_SjLj_Unregister") unreg_idx = (uint32_t)i;
                if (s == "_malloc") other_idx = (uint32_t)i;
            }
            if (reg_idx == UINT32_MAX || unreg_idx == UINT32_MAX) {
                printf("  this app does not import the SjLj pair\n");
                return 0;
            }
            const uint32_t reg_trap = loader.imports()[reg_idx].trap_addr;
            const uint32_t unreg_trap = loader.imports()[unreg_idx].trap_addr;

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
            // Spaced well past the 44 bytes a frame is, so that a walk which
            // read one frame's fields out of the next would read zeroes rather
            // than a neighbour's link and look like it worked.
            constexpr uint32_t kFrames = 5;
            const uint32_t frame0 = kScratch + 0x1000;
            auto frame = [&](uint32_t i) { return frame0 + i * 0x100; };

            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            uint64_t stopped = 0;
            // One trap through the ordinary door, which is what installs the
            // loop's table (see ObjCBridge::dispatch): the first trap any
            // interpreter takes always goes the long way, and a probe that did
            // not know that would report its first push as a stop.
            {
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                probe.cpu().r[0] = 0;   // refused, so the chain is untouched
                bridge.dispatch(probe, reg_idx);
            }
            // A push or a pop through the interpreter's own loop: the pc goes
            // to the trap exactly as a guest `bl` would put it there, and the
            // loop either answers and runs on to the return sentinel or stops
            // and hands the trap out. Both are counted.
            auto by_loop = [&](uint32_t trap, uint32_t f) {
                probe.cpu().sp() = sp;
                StopReason r = probe.call(trap, {f}, 64);
                if (r == StopReason::ImportTrap) {
                    ++stopped;
                    bridge.dispatch(probe, probe.stopImport());
                    r = probe.run(64);
                }
                return r;
            };
            // ...and the same call through the bridge's door, which is where
            // compiled code and every other engine still arrives.
            auto by_bridge = [&](uint32_t idx, uint32_t f) {
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                probe.cpu().r[0] = f;
                bridge.dispatch(probe, idx);
            };
            // What the chain looks like from guest memory, starting at the head
            // LibcBridge is holding. Bounded, because a wrong answer here is a
            // list that does not end.
            auto chain = [&](uint32_t most) {
                std::vector<uint32_t> out;
                for (uint32_t at = bridge.libc().sjljTop();
                     at && out.size() < most; at = memory.read<uint32_t>(at)) {
                    out.push_back(at);
                    if (std::find(out.begin(), out.end() - 1, at) != out.end() - 1)
                        break;  // a loop, which is the shape a lost head takes
                }
                return out;
            };
            auto say = [&](const char* what, const std::vector<uint32_t>& got) {
                printf("  %-46s", what);
                for (uint32_t f : got) printf(" %#x", f);
                if (got.empty()) printf(" (empty)");
                printf("\n");
            };
            const uint32_t base = bridge.libc().sjljTop();
            printf("  chain head on arrival                          %#x\n", base);

            // The table is a list of two and not a policy. A push is answered
            // in the loop; malloc, which is on the bridge's *unlocked* list and
            // is therefore just as cheap there, still stops -- because
            // "answerable without the bridge's lock" and "answerable without
            // the bridge" are different claims and this is where they are held
            // apart. Reported by name rather than asserted here, so that the
            // IOS32_SJLJ_FAST=0 run says the opposite of the first line and the
            // same thing on the second.
            {
                const uint64_t was = stopped;
                by_loop(reg_trap, frame(0));
                by_loop(unreg_trap, frame(0));
                printf("  the pair through the loop stopped              %llu "
                       "times\n", (unsigned long long)(stopped - was));
            }
            if (other_idx != UINT32_MAX) {
                const uint64_t was = stopped;
                probe.cpu().sp() = sp;
                probe.cpu().r[0] = 16;
                StopReason r = probe.call(loader.imports()[other_idx].trap_addr,
                                          {16}, 64);
                if (r == StopReason::ImportTrap) {
                    ++stopped;
                    bridge.dispatch(probe, probe.stopImport());
                }
                printf("  _malloc through the loop stopped               %llu "
                       "times\n", (unsigned long long)(stopped - was));
            }
            // memcpy and memset, which the loop answers itself as well: copies
            // and fills in guest memory and nothing else. A guest can
            // load its atlases through millions of small memcpys. A range
            // that is not all mapped still stops, so LibcBridge can say why.
            {
                uint32_t cpy = UINT32_MAX, set = UINT32_MAX;
                for (size_t i = 0; i < loader.imports().size(); ++i) {
                    const std::string& s = loader.imports()[i].symbol;
                    if (s == "_memcpy") cpy = loader.imports()[i].trap_addr;
                    if (s == "_memset") set = loader.imports()[i].trap_addr;
                }
                const uint32_t src = kScratch + 0x8000, dst = kScratch + 0x8100;
                for (uint32_t k = 0; k < 64; ++k) memory.write<uint8_t>(src + k, (uint8_t)(k * 3 + 1));
                const uint64_t was = stopped;
                auto loop_call = [&](uint32_t trap, std::vector<uint32_t> args) {
                    probe.cpu().sp() = sp;
                    StopReason r = probe.call(trap, args, 64);
                    if (r == StopReason::ImportTrap) {
                        ++stopped;
                        bridge.dispatch(probe, probe.stopImport());
                    }
                    return probe.cpu().r[0];
                };
                if (cpy != UINT32_MAX) {
                    const uint32_t back = loop_call(cpy, {dst, src, 40});
                    printf("  memcpy through the loop answers its dest       %d\n", back == dst ? 1 : 0);
                    printf("  ...copies the 40 bytes                         %d\n",
                           memcmp(memory.host(dst), memory.host(src), 40) == 0 ? 1 : 0);
                    printf("  ...and not the 41st                            %d\n",
                           memory.read<uint8_t>(dst + 40) == 0 ? 1 : 0);
                }
                if (set != UINT32_MAX) {
                    loop_call(set, {dst + 8, 0x5A, 8});
                    printf("  memset through the loop fills its 8 bytes      %d\n",
                           memory.read<uint32_t>(dst + 8) == 0x5A5A5A5Au &&
                                   memory.read<uint32_t>(dst + 12) == 0x5A5A5A5Au &&
                                   memory.read<uint8_t>(dst + 16) == memory.read<uint8_t>(src + 16)
                               ? 1 : 0);
                }
                // And the reads, which answer from guest memory alone.
                uint32_t len = UINT32_MAX, cmp = UINT32_MAX;
                for (size_t i = 0; i < loader.imports().size(); ++i) {
                    const std::string& s = loader.imports()[i].symbol;
                    if (s == "_strlen") len = loader.imports()[i].trap_addr;
                    if (s == "_strcmp") cmp = loader.imports()[i].trap_addr;
                }
                const uint32_t s1 = kScratch + 0x8200, s2 = kScratch + 0x8240;
                memcpy(memory.host(s1), "alpha", 6);
                memcpy(memory.host(s2), "alphb", 6);
                if (len != UINT32_MAX)
                    printf("  strlen through the loop                        %u\n",
                           loop_call(len, {s1}));
                if (cmp != UINT32_MAX)
                    printf("  strcmp alpha/alphb through the loop            %d\n",
                           static_cast<int32_t>(loop_call(cmp, {s1, s2})));
                printf("  the two through the loop stopped               %llu times\n",
                       (unsigned long long)(stopped - was));
                if (cmp != UINT32_MAX) {
                    const uint64_t before = stopped;
                    // A null string is LibcBridge's to read as empty.
                    loop_call(cmp, {0, s2});
                    printf("  ...and a null string stopped                   %llu times\n",
                           (unsigned long long)(stopped - before));
                }
                if (cpy != UINT32_MAX) {
                    const uint64_t before = stopped;
                    // Into the hole above the scratch span: not mapped, so the
                    // loop declines and the bridge refuses it.
                    loop_call(cpy, {kScratch + kSpan - 8, src, 64});
                    printf("  ...and one that runs off the map stopped       %llu times\n",
                           (unsigned long long)(stopped - before));
                }
            }

            // ---- one door, then the other, then both at once
            //
            // The order matters: the pop has to find what the push left, and a
            // pop through the door the push did not use is the only way to say
            // that there is one chain rather than two that happen to agree.
            for (uint32_t f = 0; f < kFrames; ++f) by_loop(reg_trap, frame(f));
            say("pushed through the loop, innermost first", chain(kFrames + 2));
            for (uint32_t f = kFrames; f-- > 0;) by_bridge(unreg_idx, frame(f));
            printf("  popped through the bridge, head back to        %#x\n",
                   bridge.libc().sjljTop());

            for (uint32_t f = 0; f < kFrames; ++f) by_bridge(reg_idx, frame(f));
            say("pushed through the bridge", chain(kFrames + 2));
            for (uint32_t f = kFrames; f-- > 0;) by_loop(unreg_trap, frame(f));
            printf("  popped through the loop, head back to          %#x\n",
                   bridge.libc().sjljTop());

            for (uint32_t f = 0; f < kFrames; ++f) {
                if (f & 1) by_bridge(reg_idx, frame(f));
                else by_loop(reg_trap, frame(f));
            }
            say("pushed through both doors alternately", chain(kFrames + 2));

            // ---- what neither door will take
            //
            // The frame is a guest address the caller chose. Both doors bound
            // it the same way and both refuse silently, because the call is
            // void and there is nowhere to say no; what must be true is that
            // they refuse the *same* things, or a guest is on the chain under
            // one engine and not the other.
            const uint32_t top_before = bridge.libc().sjljTop();
            // 0x88000000 is the hole between the malloc heap (which ends at
            // 0x80000000) and the mmap arena, and it is a hole on purpose: the
            // first draft of this probe used 0x7FFF0000 for "unmapped" and both
            // doors accepted it, because that address is 768 MB inside the
            // guest's own heap. An address is unmapped because the region list
            // says so and not because it looks big.
            const uint32_t bad[] = {0, frame(0) + 1, frame(0) + 2, 0x88000000u};
            for (uint32_t b : bad) {
                by_loop(reg_trap, b);
                by_bridge(reg_idx, b);
            }
            printf("  %-46s %s\n", "four refusals each way leave the head",
                   bridge.libc().sjljTop() == top_before ? "where it was"
                                                         : "SOMEWHERE ELSE");

            // ---- a raise walks what the loop built
            //
            // The real driver, over the real chain, from the head the loop
            // pushed. Every frame is zeroed but for its link, which is a frame
            // that registered only so something further out could be reached
            // through it -- personality zero, so the search asks nothing and
            // carries on -- and the answer at the end of a chain nobody
            // catches from is _URC_END_OF_STACK, which is 5.
            const uint32_t exc = kScratch + 0x8000;
            memset(memory.host(exc), 0, 32);
            {
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                probe.cpu().r[0] = exc;
                std::string werr;
                const bool ok = bridge.libc().call("__Unwind_SjLj_RaiseException",
                                                   probe, bridge, &werr);
                printf("  a raise over that chain answered              %s %u%s%s\n",
                       ok ? "yes" : "no", probe.cpu().r[0],
                       werr.empty() ? "" : " ", werr.c_str());
            }
            say("...and left the chain", chain(kFrames + 2));
            // And that the walk really crossed every frame rather than
            // stopping at the first: the outermost frame's own link is poisoned
            // to something that is not a frame, and the refusal names the frame
            // it was reached *from*. Nothing else on the chain can produce that
            // name, so the message is the proof of where the walk got to.
            {
                const uint32_t last = frame(0);
                const uint32_t was = memory.read<uint32_t>(last);
                memory.write<uint32_t>(last, 0x7FFF0001u);
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                probe.cpu().r[0] = exc;
                std::string werr;
                bridge.libc().call("__Unwind_SjLj_RaiseException", probe, bridge,
                                   &werr);
                printf("  a poisoned outermost link is caught at        %s\n",
                       werr.c_str());
                memory.write<uint32_t>(last, was);
            }
            for (uint32_t f = kFrames; f-- > 0;) by_loop(unreg_trap, frame(f));
            printf("  everything popped, head back to                %#x\n",
                   bridge.libc().sjljTop());

            // ---- and the cadence the loop owes the bridge
            //
            // A trap the loop answers never reaches ObjCBridge::dispatch, and
            // the pump that gives the other guest threads their turns is paced
            // in traps. So the loop stops of its own accord every
            // kFastTrapRun-th one and hands its count over. Counted here
            // because "the cadence is preserved" is the claim the whole change
            // rests on for anything with a second thread in it, and a number
            // nobody checks is a number that drifts.
            //
            // Push and pop in pairs, so the chain is where it started at the
            // end of it. The period is kFastTrapRun answered plus the one that
            // stops.
            {
                const uint64_t before = stopped;
                constexpr uint32_t kRuns = 3;
                const uint32_t traps = kRuns * (kFastTrapRun + 1);
                for (uint32_t i = 0; i < traps / 2; ++i) {
                    by_loop(reg_trap, frame(0));
                    by_loop(unreg_trap, frame(0));
                }
                printf("  %u traps through the loop stopped              %llu "
                       "(one per %u)\n", (traps / 2) * 2,
                       (unsigned long long)(stopped - before), kFastTrapRun + 1);
            }
            printf("  head at the end                                %#x\n",
                   bridge.libc().sjljTop());
            // And what the instrument saw, which is the other half of the
            // claim. A trap the loop answers never reaches the bridge, so it
            // is counted where it is taken -- IOS32_SYMHIST and the heartbeat
            // that armed itself on the device read one array, and the
            // histogram is what named this pair in the first place. With
            // IOS32_SYMHIST set the counts below have to be the same in all
            // three routes: the instrument may not depend on who answered.
            bridge.reportSymbolHistogram();
            return 0;
        }
