// Part of core/host/m32run.cpp: main's probe --blockcounts.
        if (do_blockcounts) {
            hdr("the count of the guest's heap blocks");
            // The guest's blocks as its compiler lays them out for armv7, in
            // guest memory: a literal with the stack block's class, flags
            // that say it has copy and dispose helpers and a signature, an
            // invoke, a descriptor {0, size, copy, dispose, signature}, and
            // its captures after the header -- the first always the address
            // of a cell its invoke counts its runs in. The helpers are guest
            // code assembled below, as clang writes them: the copy helper
            // calls _Block_object_assign for each capture that needs one and
            // the dispose helper _Block_object_dispose, both through their
            // traps. A __block variable is a byref struct {isa, forwarding,
            // flags, size, keep, destroy, x} whose keep moves x into the heap
            // struct, as ARC's does, and whose destroy counts itself and
            // releases x; and one with no helpers. The captured objects are
            // instances of a guest class whose -dealloc counts itself and
            // sends [super dealloc], made in place as an app of the era's are.
            //
            // Each line says what the counts were along the way, whether the
            // dispose helpers ran and how many times, whether the object a
            // copy captured was freed, and when. IOS32_BLOCKS_COUNTED=0 is
            // the side as it was: nothing a copy captured is ever let go of.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0F40000u, span = 0x10000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            const uint32_t stack_top = scratch + span - 256;
            auto say = [](const char* what, const std::string& value) {
                printf("  %-64s %s\n", what, value.c_str());
            };
            auto call = [&](const char* sym, const std::vector<uint32_t>& regs) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return 0;
                }
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                for (size_t i = 0; i < regs.size() && i < 4; ++i) probe.cpu().r[i] = regs[i];
                probe.cpu().lr() = 0;
                probe.cpu().pc() = trap;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: %s\n", sym, br.error.c_str());
                    return 0;
                }
                return probe.cpu().r[0];
            };
            const uint32_t stack_isa = bridge.stackBlockIsa();
            uint32_t global_isa = 0;
            for (const auto& imp : loader.imports()) {
                if (imp.symbol == "__NSConcreteGlobalBlock" && !imp.sites.empty())
                    global_isa = memory.read<uint32_t>(imp.sites.front());
            }
            if (!stack_isa) {
                say("the stack block's class", "is not bound in this image");
                return 1;
            }

            // ---- the guest code
            uint32_t code_at = scratch;
            std::vector<uint32_t> arm;
            auto movw = [&](uint32_t rd, uint32_t v) {
                arm.push_back(0xE3000000u | ((v >> 12) & 0xFu) << 16 | rd << 12 | (v & 0xFFFu));
            };
            auto movt = [&](uint32_t rd, uint32_t v) {
                arm.push_back(0xE3400000u | ((v >> 12) & 0xFu) << 16 | rd << 12 | (v & 0xFFFu));
            };
            auto load = [&](uint32_t rd, uint32_t v) {
                movw(rd, v & 0xFFFFu);
                movt(rd, v >> 16);
            };
            auto ldr = [&](uint32_t rd, uint32_t rn, uint32_t off) {
                arm.push_back(0xE5900000u | rn << 16 | rd << 12 | off);
            };
            auto str = [&](uint32_t rd, uint32_t rn, uint32_t off) {
                arm.push_back(0xE5800000u | rn << 16 | rd << 12 | off);
            };
            auto addi = [&](uint32_t rd, uint32_t rn, uint32_t imm) {
                arm.push_back(0xE2800000u | rn << 16 | rd << 12 | imm);
            };
            auto movi = [&](uint32_t rd, uint32_t imm) { arm.push_back(0xE3A00000u | rd << 12 | imm); };
            auto mov = [&](uint32_t rd, uint32_t rm) { arm.push_back(0xE1A00000u | rd << 12 | rm); };
            auto blx = [&](uint32_t rm) { arm.push_back(0xE12FFF30u | rm); };
            auto push = [&] { arm.push_back(0xE92D4070u); };  // push {r4, r5, r6, lr}
            auto pop = [&] { arm.push_back(0xE8BD8070u); };   // pop {r4, r5, r6, pc}
            auto bxlr = [&] { arm.push_back(0xE12FFF1Eu); };
            // Puts what `arm` holds at the next code address and answers it.
            auto emit = [&] {
                const uint32_t at = code_at;
                memcpy(memory.host(at), arm.data(), arm.size() * 4);
                code_at += static_cast<uint32_t>((arm.size() * 4 + 15) & ~15u);
                arm.clear();
                return at;
            };
            const uint32_t assign_trap = loader.trapForSymbol("__Block_object_assign");
            const uint32_t dispose_trap = loader.trapForSymbol("__Block_object_dispose");
            const uint32_t release_trap = loader.trapForSymbol("_objc_release");
            // A capture: where it is in the literal and the kind its helpers
            // name it by (3 an object, 7 a block, 8 a __block variable).
            struct Capture {
                uint32_t off;
                uint32_t kind;
            };
            // The copy helper (dst, src) and the dispose helper (src) for a
            // literal whose captures are these.
            auto helpers = [&](const std::vector<Capture>& caps) -> std::pair<uint32_t, uint32_t> {
                push();
                mov(4, 0);
                mov(5, 1);
                for (const Capture& c : caps) {
                    addi(0, 4, c.off);
                    ldr(1, 5, c.off);
                    movi(2, c.kind);
                    load(12, assign_trap);
                    blx(12);
                }
                pop();
                const uint32_t copy = emit();
                push();
                mov(4, 0);
                for (const Capture& c : caps) {
                    ldr(0, 4, c.off);
                    movi(1, c.kind);
                    load(12, dispose_trap);
                    blx(12);
                }
                pop();
                return {copy, emit()};
            };
            // invoke(block): ++*(block->captures[0]).
            ldr(1, 0, 20);
            ldr(2, 1, 0);
            addi(2, 2, 1);
            str(2, 1, 0);
            bxlr();
            const uint32_t invoke = emit();
            // A byref's keep(dst, src), ARC's move of x at +24, and its
            // destroy(byref): ++destroys, objc_release(byref->x).
            const uint32_t destroys = scratch + 0xF000;
            ldr(2, 1, 24);
            str(2, 0, 24);
            movi(3, 0);
            str(3, 1, 24);
            bxlr();
            const uint32_t keep = emit();
            push();
            mov(4, 0);
            load(1, destroys);
            ldr(2, 1, 0);
            addi(2, 2, 1);
            str(2, 1, 0);
            ldr(0, 4, 24);
            load(12, release_trap);
            blx(12);
            pop();
            const uint32_t destroy = emit();
            // The helpers each kind of literal below has.
            const auto obj_helpers = helpers({{24, 3}});           // one object
            const auto byref_helpers = helpers({{24, 8}});         // one __block variable
            const auto block_helpers = helpers({{24, 7}});         // one block
            const uint32_t arm_end = code_at;

            // The captured objects' class, as fixedlayout lays its out, with a
            // -dealloc in Thumb that counts itself and sends [super dealloc].
            const uint32_t deallocs = scratch + 0xF010;
            uint32_t text_at = scratch + 0x3000;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            uint32_t rec_at = scratch + 0x4000;
            auto record = [&](uint32_t bytes) {
                const uint32_t at = rec_at;
                rec_at += (bytes + 7) & ~7u;
                return at;
            };
            const uint32_t cls = record(128), meta = record(128);
            const uint32_t dealloc_code = code_at;
            {
                std::vector<uint16_t> thumb;
                auto mov16 = [&](uint16_t op, uint32_t rd, uint32_t v) {
                    thumb.push_back(static_cast<uint16_t>(op | (((v >> 11) & 1u) << 10) | ((v >> 12) & 0xFu)));
                    thumb.push_back(static_cast<uint16_t>((((v >> 8) & 7u) << 12) | (rd << 8) | (v & 0xFFu)));
                };
                auto tload = [&](uint32_t rd, uint32_t v) {
                    mov16(0xF240, rd, v & 0xFFFFu);
                    mov16(0xF2C0, rd, v >> 16);
                };
                const uint32_t super2 = loader.trapForSymbol("_objc_msgSendSuper2");
                thumb.insert(thumb.end(), {0xB510, 0xB082});  // push {r4, lr}; sub sp, #8
                tload(2, deallocs);
                thumb.insert(thumb.end(), {0x6813, 0x3301, 0x6013,  // ++deallocs[0]
                                           0x9000});                // str r0, [sp]
                tload(3, cls);
                thumb.insert(thumb.end(), {0x9301, 0x4668});  // str r3, [sp, #4]; mov r0, sp
                tload(1, bridge.guestSelector("dealloc"));
                tload(12, super2);
                thumb.insert(thumb.end(), {0x47E0, 0xB002, 0xBD10});  // blx ip; add sp, #8; pop {r4, pc}
                memcpy(memory.host(dealloc_code), thumb.data(), thumb.size() * 2);
                code_at += static_cast<uint32_t>((thumb.size() * 2 + 15) & ~15u);
            }
            noteCodeCopiedOutOfAnImage(scratch, code_at - scratch);
            // Lowered where they are first arrived at; each entered once, for
            // one step, as a pointer names its set -- ARM for the routines
            // above, Thumb for the -dealloc.
            for (uint32_t fn = scratch; fn < arm_end; fn += 16) {
                if (!memory.read<uint32_t>(fn)) continue;
                probe.cpu().sp() = stack_top;
                probe.callPointer(fn, {scratch + 0x8000, scratch + 0x8100}, 1);
            }
            probe.cpu().sp() = stack_top;
            probe.callPointer(dealloc_code | 1, {scratch + 0x8200, 0}, 1);
            memset(memory.host(scratch + 0x8000), 0, 0x400);
            memset(memory.host(destroys), 0, 0x40);

            const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
            const uint32_t root_meta =
                bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
            {
                const uint32_t ro = record(40), mro = record(40);
                const uint32_t name_at = text("Ios32BlockCountsProbe");
                const uint32_t methods = record(8 + 12);
                memory.write<uint32_t>(methods, 12);
                memory.write<uint32_t>(methods + 4, 1);
                memory.write<uint32_t>(methods + 8, text("dealloc"));
                memory.write<uint32_t>(methods + 12, text("v8@0:4"));
                memory.write<uint32_t>(methods + 16, dealloc_code | 1);
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, root);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, root_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, 4);  // instanceStart
                memory.write<uint32_t>(ro + 8, 8);  // instanceSize
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(ro + 20, methods);
                memory.write<uint32_t>(mro, 1);  // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                call("_objc_readClassPair", {cls});
            }
            if (!bridge.objectFor(cls)) {
                say("the captured objects' class", "could not be made");
                return 1;
            }
            auto send = [&](uint32_t to, const char* sel, std::vector<uint32_t> rest = {}) {
                rest.insert(rest.begin(), {to, bridge.guestSelector(sel)});
                return call("_objc_msgSend", rest);
            };
            uint32_t slot_at = scratch + 0x5000;
            // An object, a __weak slot naming it, and the -dealloc count it
            // started at; and whether it is gone and how many -deallocs ran.
            struct Obj {
                uint32_t word = 0, weak = 0, deallocs = 0;
            };
            auto object = [&] {
                Obj o;
                o.word = send(send(cls, "alloc"), "init");
                o.weak = slot_at;
                slot_at += 4;
                o.deallocs = memory.read<uint32_t>(deallocs);
                if (o.word) call("_objc_initWeak", {o.weak, o.word});
                return o;
            };
            auto fate = [&](const Obj& o) {
                const uint32_t ran = memory.read<uint32_t>(deallocs) - o.deallocs;
                return std::string(memory.read<uint32_t>(o.weak) ? "alive" : "freed") +
                       ", -dealloc " + std::to_string(ran);
            };

            // ---- the literals, in a "frame" of the probe's
            uint32_t frame_at = scratch + 0x6000;
            uint32_t cell_at = scratch + 0xE000;
            auto cell = [&] {
                const uint32_t at = cell_at;
                cell_at += 4;
                memory.write<uint32_t>(at, 0);
                return at;
            };
            uint32_t desc_at = scratch + 0x7000;
            const uint32_t sig = text("v4@?0");
            auto descriptor = [&](uint32_t size, uint32_t copy, uint32_t dispose) {
                const uint32_t at = desc_at;
                desc_at += 24;
                memory.write<uint32_t>(at, 0);
                memory.write<uint32_t>(at + 4, size);
                if (copy) {
                    memory.write<uint32_t>(at + 8, copy);
                    memory.write<uint32_t>(at + 12, dispose);
                    memory.write<uint32_t>(at + 16, sig);
                } else {
                    memory.write<uint32_t>(at + 8, sig);
                }
                return at;
            };
            const uint32_t desc_plain = descriptor(24, 0, 0);
            const uint32_t desc_obj = descriptor(28, obj_helpers.first, obj_helpers.second);
            const uint32_t desc_byref = descriptor(28, byref_helpers.first, byref_helpers.second);
            const uint32_t desc_block = descriptor(28, block_helpers.first, block_helpers.second);
            // A literal of one of those shapes: its runs counted in `runs`,
            // and `what` its one capture where it has one.
            auto literal = [&](uint32_t desc, uint32_t runs, uint32_t what) {
                const uint32_t at = frame_at;
                frame_at += 32;
                const bool helped = desc != desc_plain;
                memory.write<uint32_t>(at, stack_isa);
                memory.write<uint32_t>(at + 4, helped ? 0x42000000u : 0x40000000u);
                memory.write<uint32_t>(at + 8, 0);
                memory.write<uint32_t>(at + 12, invoke);
                memory.write<uint32_t>(at + 16, desc);
                memory.write<uint32_t>(at + 20, runs);
                memory.write<uint32_t>(at + 24, what);
                return at;
            };
            // A __block variable in the frame: with keep and destroy and an
            // object in x, or with neither and an int.
            auto byref = [&](bool helped, uint32_t x) {
                const uint32_t at = frame_at;
                frame_at += 32;
                memory.write<uint32_t>(at, 0);
                memory.write<uint32_t>(at + 4, at);
                memory.write<uint32_t>(at + 8, helped ? (1u << 25) : 0u);
                memory.write<uint32_t>(at + 12, helped ? 28u : 20u);
                if (helped) {
                    memory.write<uint32_t>(at + 16, keep);
                    memory.write<uint32_t>(at + 20, destroy);
                    memory.write<uint32_t>(at + 24, x);
                } else {
                    memory.write<uint32_t>(at + 16, x);
                }
                return at;
            };
            auto count = [&](uint32_t a) { return std::to_string(bridge.guestBlockRefCount(a)); };
            auto counted = [&](uint32_t a) {
                return bridge.isCountedGuestBlock(a) || bridge.isCountedGuestByref(a);
            };
            // Whether a copy or a variable went back to the heap: no longer
            // counted, and the corpse's mark over its first words, which is
            // what recycleInstance leaves.
            const uint64_t corpse = reinterpret_cast<uint64_t>(objc_getClass("Ios32Corpse"));
            auto given = [&](uint32_t a) {
                return std::string(!counted(a) && memory.read<uint64_t>(a) == corpse ? "yes" : "no");
            };
            const bool on = ObjCBridge::blocksCounted();
            say("counted", on ? "yes" : "no");

            {
                // _Block_copy and _Block_release, the copy helper's retain of
                // the capture and the dispose helper's release of it.
                Obj o = object();
                const uint32_t runs = cell();
                const uint32_t lit = literal(desc_obj, runs, o.word);
                const uint32_t c = call("__Block_copy", {lit});
                std::string s = std::string(c && c != lit ? "a copy" : "no copy") + ", " +
                                count(c) + " " + std::to_string(send(o.word, "retainCount"));
                const uint32_t c2 = call("__Block_copy", {c});
                s += ", again " + std::string(c2 == c ? "the same" : "another") + " " + count(c);
                // The literal copied again, as ARC copies one it stores after
                // a framework was handed it: the same copy, one more.
                const uint32_t c3 = call("__Block_copy", {lit});
                s += ", the literal again " + std::string(c3 == c ? "the same" : "another") + " " +
                     count(c);
                // The frame lets go of its own reference.
                send(o.word, "release");
                call("__Block_release", {c});
                call("__Block_release", {c});
                s += ", " + count(c) + " " + fate(o);
                call("__Block_release", {c});
                s += " | " + fate(o) + ", given back " + given(c);
                say("_Block_copy, _Block_copy, release, _Block_release twice", s);
                // One more: below nought, said and nothing.
                const uint32_t ran = memory.read<uint32_t>(deallocs);
                call("__Block_release", {c});
                say("...and a release past the last",
                    std::string(memory.read<uint32_t>(deallocs) == ran ? "nothing more" : "ran again"));
            }
            {
                // The ARC calls and the messages, which count a heap block as
                // _Block_copy and _Block_release do.
                Obj o = object();
                const uint32_t lit = literal(desc_obj, cell(), o.word);
                const uint32_t c = call("_objc_retainBlock", {lit});
                send(o.word, "release");
                std::string s = std::string(c != lit ? "a copy" : "no copy") + " " + count(c);
                call("_objc_retainBlock", {c});
                s += " " + count(c);
                call("_objc_retain", {c});
                s += " " + count(c);
                send(c, "retain");
                s += " " + count(c);
                const uint32_t copied = send(c, "copy");
                s += " " + count(c) + (copied == c ? " (itself)" : " (another)");
                const uint32_t strong = slot_at;
                slot_at += 4;
                call("_objc_storeStrong", {strong, c});
                s += " " + count(c);
                call("_objc_storeStrong", {strong, 0});
                s += " " + count(c);
                send(c, "release");
                call("_objc_release", {c});
                call("_objc_release", {c});
                call("_objc_release", {c});
                s += " " + count(c) + " " + fate(o);
                const uint32_t pool = call("_objc_autoreleasePoolPush", {});
                call("_objc_autorelease", {c});
                s += ", autoreleased " + count(c) + " " + fate(o);
                call("_objc_autoreleasePoolPop", {pool});
                s += ", popped " + fate(o);
                bridge.pumpThreads(false, true);
                s += ", pumped " + fate(o) + ", given back " + given(c);
                say("the ARC calls, the messages, objc_storeStrong and a pool", s);
            }
            {
                // A __block variable two blocks share: moved by the first
                // copy, counted by the second, given back by the frame at the
                // end of its scope, and destroyed only at the last release.
                Obj o = object();
                const uint32_t var = byref(true, o.word);
                const uint32_t l1 = literal(desc_byref, cell(), var);
                const uint32_t l2 = literal(desc_byref, cell(), var);
                memory.write<uint32_t>(destroys, 0);
                const uint32_t c1 = call("__Block_copy", {l1});
                const uint32_t heap = memory.read<uint32_t>(var + 4);
                std::string s = std::string(heap != var ? "moved" : "not moved") + " " + count(heap);
                const uint32_t c2 = call("__Block_copy", {l2});
                s += ", " + std::string(memory.read<uint32_t>(c2 + 24) == heap ? "shared" : "apart") +
                     " " + count(heap);
                // The frame's end: its x, emptied by the move, and its own
                // reference to the variable.
                call("_objc_release", {memory.read<uint32_t>(var + 24)});
                call("__Block_object_dispose", {var, 8});
                s += ", the frame's end " + count(heap);
                call("__Block_release", {c1});
                s += ", one block " + count(heap) + " destroy " +
                     std::to_string(memory.read<uint32_t>(destroys)) + " " + fate(o);
                call("__Block_release", {c2});
                s += " | the other: destroy " + std::to_string(memory.read<uint32_t>(destroys)) +
                     " " + fate(o) + ", given back " + given(heap);
                say("a __block variable two blocks share", s);
            }
            {
                // One with no helpers, captured once.
                const uint32_t var = byref(false, 7);
                const uint32_t lit = literal(desc_byref, cell(), var);
                const uint32_t c = call("__Block_copy", {lit});
                const uint32_t heap = memory.read<uint32_t>(var + 4);
                std::string s = std::string(heap != var ? "moved" : "not moved") + " " + count(heap) +
                                ", holds " + std::to_string(memory.read<uint32_t>(heap + 16));
                call("__Block_object_dispose", {var, 8});
                call("__Block_release", {c});
                s += " | given back " + given(heap);
                say("a __block variable with no helpers", s);
            }
            {
                // A block that captured a block: the inner one copied by the
                // outer's copy helper and released by its dispose helper.
                Obj o = object();
                const uint32_t inner = literal(desc_obj, cell(), o.word);
                const uint32_t outer = literal(desc_block, cell(), inner);
                const uint32_t c = call("__Block_copy", {outer});
                const uint32_t ci = memory.read<uint32_t>(c + 24);
                send(o.word, "release");
                std::string s = std::string(ci && ci != inner ? "the inner copied" : "not copied") +
                                " " + count(c) + " " + count(ci) + " " + fate(o);
                call("__Block_release", {c});
                s += " | " + fate(o) + ", given back " + given(c) + " " + given(ci);
                say("a block that captured a block", s);
            }
            {
                // A copy of ours captured as an object -- an `id` holding a
                // block -- is counted by the copy helper and let go of by the
                // dispose helper, as the runtime's retain of a heap block is.
                Obj o = object();
                const uint32_t inner = literal(desc_obj, cell(), o.word);
                const uint32_t ci = call("__Block_copy", {inner});
                send(o.word, "release");
                const uint32_t outer = literal(desc_obj, cell(), ci);
                const uint32_t c = call("__Block_copy", {outer});
                std::string s = count(ci);
                call("__Block_release", {ci});
                s += " " + count(ci) + " " + fate(o);
                call("__Block_release", {c});
                s += " | " + fate(o) + ", given back " + given(c) + " " + given(ci);
                say("a copy of ours captured as an object", s);
            }
            {
                // A copy of ours handed to a framework's collection as an
                // object, which the box the collection guard puts in its
                // place holds, as the box lives, for the session.
                Obj o = object();
                const uint32_t lit = literal(desc_obj, cell(), o.word);
                const uint32_t c = call("_objc_retainBlock", {lit});
                send(o.word, "release");
                void* array = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                    reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                        (void*)objc_getClass("NSMutableArray"), sel_registerName("alloc")),
                    sel_registerName("init"));
                send(bridge.handleFor(array), "addObject:", {c});
                std::string s = count(c);
                call("_objc_release", {c});
                s += " " + count(c) + " " + fate(o);
                reinterpret_cast<void (*)(void*, SEL)>(objc_msgSend)(array,
                                                                     sel_registerName("release"));
                bridge.pumpThreads(false, true);
                s += " | the array gone: " + count(c) + " " + fate(o);
                say("a copy of ours handed over as an object", s);
            }
            {
                // A __weak variable holding a copy of ours, loaded into a
                // strong one and handed to dispatch_after -- a retry's idiom --
                // then let go of by every strong reference but the queue's.
                Obj o = object();
                const uint32_t runs = cell();
                const uint32_t lit = literal(desc_obj, runs, o.word);
                const uint32_t c = call("_objc_retainBlock", {lit});
                send(o.word, "release");
                const uint32_t weak = slot_at;
                slot_at += 4;
                call("_objc_initWeak", {weak, c});
                // objc_loadWeak's, at +0 to the caller: one more until the
                // pool's end, given back at the pump after it.
                const uint32_t pool = call("_objc_autoreleasePoolPush", {});
                const uint32_t plain = call("_objc_loadWeak", {weak});
                std::string s = std::string(plain == c ? "loadWeak itself " : "loadWeak another ") +
                                count(c);
                call("_objc_autoreleasePoolPop", {pool});
                bridge.pumpThreads(false, true);
                s += ", after the pool " + count(c) + "; ";
                const uint32_t loaded = call("_objc_loadWeakRetained", {weak});
                s += std::string(loaded == c ? "itself " : "another ") + count(c);
                const uint32_t q = call("_dispatch_get_current_queue", {});
                call("_dispatch_after", {0, 0, q, loaded});
                s += " " + count(c);
                call("_objc_release", {loaded});
                call("_objc_release", {c});
                s += " " + count(c) + " " + fate(o);
                for (int k = 0; k < 4 && !memory.read<uint32_t>(runs); ++k) bridge.pumpThreads(false, true);
                s += " | ran " + std::to_string(memory.read<uint32_t>(runs)) + " " + fate(o) +
                     ", the variable " + (memory.read<uint32_t>(weak) ? "names it" : "nil") +
                     ", loads " + (call("_objc_loadWeakRetained", {weak}) ? "something" : "nil");
                say("a __weak block loaded and handed to dispatch_after", s);
            }
            {
                // A block on a global queue and one on a serial queue of the
                // guest's, each run on a guest thread of its own: the queue's
                // reference goes back when the pump finds the thread done.
                Obj g = object(), k = object();
                const uint32_t runs_g = cell(), runs_k = cell();
                const uint32_t global_q = call("_dispatch_get_global_queue", {0, 0});
                const uint32_t serial_q = call("_dispatch_queue_create", {text("probe.counts"), 0});
                call("_dispatch_async", {global_q, literal(desc_obj, runs_g, g.word)});
                call("_dispatch_async", {serial_q, literal(desc_obj, runs_k, k.word)});
                send(g.word, "release");
                send(k.word, "release");
                for (int round = 0; round < 400; ++round) {
                    bridge.pumpThreads(false, true);
                    if (memory.read<uint32_t>(g.weak) == 0 && memory.read<uint32_t>(k.weak) == 0)
                        break;
                    std::this_thread::sleep_for(std::chrono::milliseconds(5));
                }
                // Each one's fate by its __weak slot, and the -deallocs of the
                // two together: both were made before either could go.
                auto there = [&](const Obj& o) {
                    return std::string(memory.read<uint32_t>(o.weak) ? "alive" : "freed");
                };
                say("blocks run on a global queue's thread and a serial queue's",
                    "ran " + std::to_string(memory.read<uint32_t>(runs_g)) + " " + there(g) +
                        "; ran " + std::to_string(memory.read<uint32_t>(runs_k)) + " " + there(k) +
                        ", -dealloc " +
                        std::to_string(memory.read<uint32_t>(deallocs) - g.deallocs));
            }
            {
                // The last release where the guest may not be entered: the
                // helper waits for the pump, runs there once, and the copy
                // is given back then.
                Obj o = object();
                const uint32_t lit = literal(desc_obj, cell(), o.word);
                const uint32_t c = call("__Block_copy", {lit});
                send(o.word, "release");
                std::string s;
                {
                    ObjCBridge::NoGuestEntryForBlocks refused;
                    call("__Block_release", {c});
                    s = count(c) + " " + fate(o) + ", counted " + (counted(c) ? "yes" : "no");
                }
                bridge.pumpThreads(false, true);
                s += " | pumped " + fate(o) + ", given back " + given(c);
                bridge.pumpThreads(false, true);
                s += ", again " + fate(o);
                say("the last release where the guest is not entered", s);
            }
            {
                // A release from a host thread, made at the pump.
                Obj o = object();
                const uint32_t lit = literal(desc_obj, cell(), o.word);
                const uint32_t c = call("__Block_copy", {lit});
                send(o.word, "release");
                std::thread([&] { bridge.releaseGuestBlockLater(c); }).join();
                std::string s = count(c) + " " + fate(o);
                bridge.pumpThreads(false, true);
                s += " | pumped " + fate(o) + ", given back " + given(c);
                say("a release from a host thread", s);
            }
            {
                // dispatch_async's copy, held by the queue until the block has
                // run: what an object only the block still held is freed at.
                Obj o = object();
                const uint32_t runs = cell();
                const uint32_t lit = literal(desc_obj, runs, o.word);
                const uint32_t q = call("_dispatch_get_current_queue", {});
                call("_dispatch_async", {q, lit});
                send(o.word, "release");
                std::string s = std::string("ran ") + std::to_string(memory.read<uint32_t>(runs)) +
                                " " + fate(o);
                for (int k = 0; k < 4 && !memory.read<uint32_t>(runs); ++k) bridge.pumpThreads(false, true);
                s += " | ran " + std::to_string(memory.read<uint32_t>(runs)) + " " + fate(o);
                say("dispatch_async to the main queue, the object let go of", s);
            }
            {
                // dispatch_after, likewise, and one for never, given back at once.
                Obj o = object();
                const uint32_t runs = cell();
                const uint32_t lit = literal(desc_obj, runs, o.word);
                const uint32_t q = call("_dispatch_get_current_queue", {});
                call("_dispatch_after", {0, 0, q, lit});
                send(o.word, "release");
                for (int k = 0; k < 4 && !memory.read<uint32_t>(runs); ++k) bridge.pumpThreads(false, true);
                std::string s = "ran " + std::to_string(memory.read<uint32_t>(runs)) + " " + fate(o);
                Obj n = object();
                const uint32_t never = literal(desc_obj, cell(), n.word);
                call("_dispatch_after", {0xFFFFFFFFu, 0xFFFFFFFFu, q, never});
                send(n.word, "release");
                s += "; for never: " + fate(n);
                say("dispatch_after now, and for never", s);
            }
            {
                // A block a send hands a framework method that takes one
                // (`@?`): a host class of the probe's whose methods keep it
                // with _Block_copy, call it, let it go with _Block_release,
                // or call one they are handed without keeping it. A
                // framework's copy holds the guest's copy, and its release is
                // the guest copy's, made at the pump; a block only called is
                // given back as the send ends.
                // IOS32_BLOCK_WRAPPERS_COUNTED=0 is blockFor's wrapper, which
                // keeps its copy for the session.
                static void* kept = nullptr;
                static void* only = nullptr;
                static void* held = nullptr;
                static void* raw = nullptr;
                using CopyFn = void* (*)(const void*);
                using ReleaseFn = void (*)(const void*);
                static CopyFn const block_copy = (CopyFn)dlsym(RTLD_DEFAULT, "_Block_copy");
                static ReleaseFn const block_release =
                    (ReleaseFn)dlsym(RTLD_DEFAULT, "_Block_release");
                struct HostBlock {
                    void* isa;
                    int32_t flags, reserved;
                    void (*invoke)(void*);
                };
                Class holder = objc_getClass("Ios32BlockCountsHolder");
                if (!holder) {
                    holder = objc_allocateClassPair(objc_getClass("NSObject"),
                                                    "Ios32BlockCountsHolder", 0);
                    Class holder_meta = object_getClass((id)holder);
                    class_addMethod(holder_meta, sel_registerName("ios32Keep:"),
                                    (IMP) + [](id, SEL, void* block) { kept = block_copy(block); },
                                    "v@:@?");
                    class_addMethod(holder_meta, sel_registerName("ios32Call"),
                                    (IMP) + [](id, SEL) {
                                        if (kept) static_cast<HostBlock*>(kept)->invoke(kept);
                                    },
                                    "v@:");
                    class_addMethod(holder_meta, sel_registerName("ios32LetGo"),
                                    (IMP) + [](id, SEL) {
                                        if (kept) block_release(kept);
                                        kept = nullptr;
                                    },
                                    "v@:");
                    class_addMethod(holder_meta, sel_registerName("ios32Only:"),
                                    (IMP) + [](id, SEL, void* block) {
                                        only = block;
                                        if (block) static_cast<HostBlock*>(block)->invoke(block);
                                    },
                                    "v@:@?");
                    class_addMethod(holder_meta, sel_registerName("ios32Hold:"),
                                    (IMP) + [](id, SEL, void* object) { held = object; },
                                    "v@:@");
                    class_addMethod(holder_meta, sel_registerName("ios32CallHeld"),
                                    (IMP) + [](id, SEL) {
                                        if (held) static_cast<HostBlock*>(held)->invoke(held);
                                    },
                                    "v@:");
                    // One that keeps the block it is handed without copying it,
                    // as no framework should, and calls it, or copies it, later.
                    class_addMethod(holder_meta, sel_registerName("ios32KeepRaw:"),
                                    (IMP) + [](id, SEL, void* block) { raw = block; },
                                    "v@:@?");
                    class_addMethod(holder_meta, sel_registerName("ios32CallRaw"),
                                    (IMP) + [](id, SEL) {
                                        if (raw) static_cast<HostBlock*>(raw)->invoke(raw);
                                    },
                                    "v@:");
                    class_addMethod(holder_meta, sel_registerName("ios32CopyRaw"),
                                    (IMP) + [](id, SEL) {
                                        if (!raw) return;
                                        void* copy = block_copy(raw);
                                        static_cast<HostBlock*>(copy)->invoke(copy);
                                        block_release(copy);
                                    },
                                    "v@:");
                    objc_registerClassPair(holder);
                }
                const uint32_t h = bridge.handleFor((void*)holder);
                Obj o = object();
                const uint32_t runs = cell();
                const uint32_t lit = literal(desc_obj, runs, o.word);
                send(h, "ios32Keep:", {lit});
                const uint32_t c = kept ? bridge.guestBlockBody(kept) : 0;
                send(o.word, "release");
                std::string s = std::string(c && c != lit ? "kept a copy" : "kept nothing") +
                                " " + count(c) + " " + fate(o);
                send(h, "ios32Call");
                s += ", ran " + std::to_string(memory.read<uint32_t>(runs));
                send(h, "ios32LetGo");
                s += ", let go " + fate(o);
                bridge.pumpThreads(false, true);
                s += " | pumped " + fate(o) + ", given back " + given(c);
                say("a block a framework method keeps, calls and lets go of", s);

                Obj p = object();
                const uint32_t runs2 = cell();
                const uint32_t lit2 = literal(desc_obj, runs2, p.word);
                send(h, "ios32Only:", {lit2});
                const uint32_t c2 = only ? bridge.guestBlockBody(only) : 0;
                std::string t = "ran " + std::to_string(memory.read<uint32_t>(runs2)) + ", " +
                                (c2 && c2 != lit2 ? "a copy" : "no copy") + ", given back " +
                                given(c2) + ", the object " +
                                std::to_string(send(p.word, "retainCount")) + " " + fate(p);
                send(p.word, "release");
                t += " | " + fate(p);
                say("a block a framework method only calls", t);

                // A copy of ours a framework method takes as an object
                // (`@`): blockFor's wrapper, which holds the copy for the
                // session, so the guest's own release leaves it alive.
                Obj q = object();
                const uint32_t runs3 = cell();
                const uint32_t lit3 = literal(desc_obj, runs3, q.word);
                const uint32_t c3 = call("_objc_retainBlock", {lit3});
                send(q.word, "release");
                send(h, "ios32Hold:", {c3});
                std::string u = count(c3);
                call("_objc_release", {c3});
                u += " " + count(c3) + " " + fate(q);
                send(h, "ios32CallHeld");
                u += ", ran " + std::to_string(memory.read<uint32_t>(runs3));
                say("a copy of ours a framework method holds as an object", u);

                // A wrapper a framework kept without copying it: its send's
                // copy is given back as the send ends, and a call through the
                // wrapper later, or through a copy made of it later, is
                // declined rather than run on whatever the cell holds now.
                Obj r = object();
                const uint32_t runs4 = cell();
                const uint32_t lit4 = literal(desc_obj, runs4, r.word);
                send(h, "ios32KeepRaw:", {lit4});
                const uint32_t c4 = raw ? bridge.guestBlockBody(raw) : 0;
                std::string v = "its copy given back " + given(c4);
                send(h, "ios32CallRaw");
                v += ", called later: ran " + std::to_string(memory.read<uint32_t>(runs4));
                // The cell handed to another block, as allocGuest hands a
                // freed cell of the size to the next: a heap block's flags
                // with a count of one at +4 and a counter of its own as its
                // capture. A copy made now must count neither, and a call
                // through it must not run that block. Only where the copy was
                // given back: a live one, as the switches leave it, is let be.
                const bool freed4 = c4 && given(c4) == "yes";
                const uint64_t had_head = freed4 ? memory.read<uint64_t>(c4) : 0;
                const uint32_t had_capture = freed4 ? memory.read<uint32_t>(c4 + 20) : 0;
                const uint32_t runs6 = cell();
                constexpr uint32_t kOtherFlags = 0x43000002u;  // signature, helpers, NEEDS_FREE, one
                if (freed4) {
                    memory.write<uint32_t>(c4 + 4, kOtherFlags);
                    memory.write<uint32_t>(c4 + 20, runs6);
                }
                send(h, "ios32CopyRaw");
                v += ", copied later and called: ran " + std::to_string(memory.read<uint32_t>(runs4)) +
                     ", the cell's block " +
                     (!freed4 ? "not there"
                      : memory.read<uint32_t>(c4 + 4) == kOtherFlags ? "uncounted"
                                                                     : "counted") +
                     " and ran " + std::to_string(memory.read<uint32_t>(runs6));
                if (freed4) {
                    memory.write<uint64_t>(c4, had_head);
                    memory.write<uint32_t>(c4 + 20, had_capture);
                }
                bridge.pumpThreads(false, true);
                send(r.word, "release");
                v += " | " + fate(r);
                say("a wrapper a framework kept without copying it", v);
            }
            {
                // A literal's release is nothing, a stack one or a global one,
                // and so is a word that is no block: said, and left alone.
                const uint32_t lit = literal(desc_plain, cell(), 0);
                call("__Block_release", {lit});
                std::string s = "a stack literal: " +
                                std::string(memory.read<uint32_t>(lit) == stack_isa ? "as it was" : "touched");
                if (global_isa) {
                    const uint32_t g = literal(desc_plain, cell(), 0);
                    memory.write<uint32_t>(g, global_isa);
                    memory.write<uint32_t>(g + 4, 0x50000000u);
                    s += std::string(", a global one: ") +
                         (call("__Block_copy", {g}) == g ? "itself" : "a copy");
                    call("__Block_release", {g});
                }
                const uint32_t words = scratch + 0xE800;
                memory.write<uint32_t>(words, 0x12345678u);
                call("__Block_release", {words});
                s += ", a word: " + std::string(memory.read<uint32_t>(words) == 0x12345678u
                                                     ? "as it was"
                                                     : "touched");
                say("releases of what is not a copy of ours", s);
            }
            say("what is alive at the end", bridge.guestBlockCountsLine());
        }
