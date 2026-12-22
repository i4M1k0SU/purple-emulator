// Part of core/host/m32run.cpp: main's probe --blockscope.
        if (do_blockscope) {
            hdr("a block a framework passes the guest");
            // A framework calls a method of the guest's with a block. The
            // block is the caller's: a guest that only calls it leaves no
            // reference to it behind, and a caller that checks afterwards
            // that its block is gone -- Swift does, for a closure it passed
            // as non-escaping, which it hands over as a block on the heap
            // and lets go of when the call returns -- finds that it is. A
            // guest that keeps it has it copied or retained where it asks.
            // See ObjCBridge::NativeBlockScope.
            //
            // The block is made here by hand, in this function's frame, as
            // the compiler lays one out: the stack block's class, a
            // descriptor with a copy and a dispose helper, a signature. The
            // helpers count, which is the whole of what a caller's check
            // reads -- the runtime runs the first once for each copy of the
            // block to the heap and the second when the last reference to
            // such a copy goes, and neither otherwise.
            //
            // The guest's methods are guest code, assembled below and
            // lowered where the interpreter arrives in them. Each is put
            // over a method of a host class, as a guest's category is, and a
            // host send of the name then enters it through the trampoline.
            //
            //   call:   table->seen = block; block();
            //   keep:   table->seen = table->fn(block); table->seen();
            //   send:   table->seen = objc_msgSend(block, table->sel); table->seen();
            //
            // table->fn is the trap of _Block_copy, objc_retainBlock or
            // objc_retain, and table->sel is -retain or -copy.
            //
            // Each method takes a second argument, which no routine reads:
            // the address of its own first instruction. Code outside an image
            // is lowered in the instruction set the arrival names, a method
            // entered from a trampoline names none, and a register holding
            // the address exactly is what says ARM. See
            // Interpreter::modeWitness.
            //
            // IOS32_BLOCK_SCOPE=0 is the arm that takes a reference to every
            // block as it arrives. A class method that takes a block is
            // another matter:
            // a framework sending one a guest took over is answered by the
            // framework's own, and IOS32_BLOCK_POLYFILL=0 is the arm that
            // hands it the guest's.
            static const uint32_t kCode[] = {
                // call: at 0x00, its table's address at 0x20
                0xe92d4070, 0xe1a04002, 0xe59f5010, 0xe5854000,
                0xe1a00004, 0xe594c00c, 0xe12fff3c, 0xe8bd8070,
                0xc0c01000, 0xe320f000, 0xe320f000, 0xe320f000,
                0xe320f000, 0xe320f000, 0xe320f000, 0xe320f000,
                // keep: at 0x40, its table's address at 0x70
                0xe92d4070, 0xe1a04002, 0xe59f5020, 0xe1a00004,
                0xe595c004, 0xe12fff3c, 0xe5850000, 0xe590c00c,
                0xe12fff3c, 0xe8bd8070, 0xe320f000, 0xe320f000,
                0xc0c01000, 0xe320f000, 0xe320f000, 0xe320f000,
                // send: at 0x80, its table's address at 0xb4
                0xe92d4070, 0xe1a04002, 0xe59f5024, 0xe1a00004,
                0xe5951008, 0xe595c00c, 0xe12fff3c, 0xe5850000,
                0xe590c00c, 0xe12fff3c, 0xe8bd8070, 0xe320f000,
                0xe320f000, 0xc0c01000,
            };
            const uint32_t scratch = 0xC0C00000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(scratch), 0, span);
            }
            memcpy(memory.host(scratch), kCode, sizeof kCode);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, sizeof kCode);
            const uint32_t call_fn = scratch + 0x00, keep_fn = scratch + 0x40;
            const uint32_t send_fn = scratch + 0x80;
            const uint32_t table = scratch + 0x1000;
            enum : uint32_t { kSeen = 0, kFn = 4, kSel = 8, kMsgSend = 12 };

            Interpreter probe(img, memory, loader);
            // Through dispatch, as the guest's own calls arrive.
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (uint32_t& r : probe.cpu().r) r = 0;
                for (size_t i = 0; i < args.size() && i < 4; ++i) probe.cpu().r[i] = args[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0;
                return probe.cpu().r[0];
            };
            auto text = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            auto trap = [&](const char* sym) {
                const uint32_t t = loader.trapForSymbol(sym);
                return t && loader.importIndexForTrap(t) != UINT32_MAX ? t : 0u;
            };
            const uint32_t copy_trap = trap("__Block_copy");
            const uint32_t retain_block_trap = trap("_objc_retainBlock");
            const uint32_t retain_trap = trap("_objc_retain");
            const uint32_t send_trap = trap("_objc_msgSend");
            if (!copy_trap || !retain_block_trap || !retain_trap || !send_trap) {
                printf("  no room for the traps this needs\n");
                return 1;
            }
            memory.write<uint32_t>(table + kMsgSend, send_trap);

            // The host class, with methods of its own under the names the
            // guest takes over. Its own count their calls and nothing else.
            static int host_instance_ran, host_class_ran;
            using Taker = void (*)(void*, SEL, void*, unsigned);
            const Taker instance_own = [](void*, SEL, void*, unsigned) { ++host_instance_ran; };
            const Taker class_own = [](void*, SEL, void*, unsigned) { ++host_class_ran; };
            Class taker = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32BlockTaker", 0);
            if (!taker) {
                printf("  the host class could not be made\n");
                return 1;
            }
            objc_registerClassPair(taker);
            Class taker_meta = object_getClass((id)taker);
            for (const char* name : {"call:at:", "keep:at:", "send:at:"})
                class_addMethod(taker, sel_registerName(name), (IMP)instance_own,
                                "v28@0:8@?16I24");
            class_addMethod(taker_meta, sel_registerName("call:at:"), (IMP)class_own,
                            "v28@0:8@?16I24");
            void* object = reinterpret_cast<void* (*)(void*, SEL)>(objc_msgSend)(
                (void*)taker, sel_registerName("new"));

            // The guest's, over them.
            auto replace = [&](Class cls, const char* name, uint32_t fn) {
                call("_class_replaceMethod", {bridge.handleFor((void*)cls),
                                              bridge.guestSelector(name), fn,
                                              text(scratch + 0x1100, "v@:@?I")});
            };
            replace(taker, "call:at:", call_fn);
            replace(taker, "keep:at:", keep_fn);
            replace(taker, "send:at:", send_fn);
            replace(taker_meta, "call:at:", call_fn);

            // A block as the compiler lays one out, with what it counts.
            struct Counts {
                int copies = 0, calls = 0, disposes = 0;
            };
            struct Descriptor {
                unsigned long reserved, size;
                void (*copy)(void*, const void*);
                void (*dispose)(const void*);
                const char* signature;
            };
            struct Literal {
                void* isa;
                int32_t flags, reserved;
                void (*invoke)(Literal*);
                const Descriptor* descriptor;
                Counts* counts;
                // What its body does besides counting, and with what.
                void (*also)(Literal*);
                void* with;
            };
            static const Descriptor descriptor = {
                0, sizeof(Literal),
                [](void* dst, const void*) { ++static_cast<Literal*>(dst)->counts->copies; },
                [](const void* gone) { ++static_cast<const Literal*>(gone)->counts->disposes; },
                "v8@?0"};
            auto in_this_frame = [&](Counts* counts) {
                Literal l{};
                l.isa = _NSConcreteStackBlock;
                l.flags = (1 << 25) | (1 << 30);  // a copy helper, a signature
                l.invoke = [](Literal* self) {
                    ++self->counts->calls;
                    if (self->also) self->also(self);
                };
                l.descriptor = &descriptor;
                l.counts = counts;
                return l;
            };
            auto host_sends = [&](void* receiver, const char* name, Literal* block) {
                const uint32_t at = !strcmp(name, "call:at:")   ? call_fn
                                    : !strcmp(name, "keep:at:") ? keep_fn
                                                                : send_fn;
                reinterpret_cast<Taker>(objc_msgSend)(receiver, sel_registerName(name), block, at);
            };
            // The guest calling a literal it still has, after the call it
            // was given it for.
            auto guest_calls = [&](uint32_t literal) {
                if (!literal || memory.regionEnd(literal) < static_cast<uint64_t>(literal) + 20)
                    return false;
                std::string why;
                return bridge.callGuestPointer(memory.read<uint32_t>(literal + 12), {literal}, {},
                                               nullptr, &why);
            };
            auto yes = [](bool b) { return b ? "yes" : "no"; };
            auto say = [](const char* what, const std::string& value) {
                printf("  %-34s  %s\n", what, value.c_str());
            };
            auto num = [](int n) { return std::to_string(n); };
            {
                const char* v = getenv("IOS32_BLOCK_SCOPE");
                say("a block is its caller's", yes(!(v && v[0] == '0')));
                v = getenv("IOS32_BLOCK_POLYFILL");
                say("a class method's is theirs", yes(!(v && v[0] == '0')));
            }

            // ---- the guest only calls it
            {
                Counts c;
                Literal block = in_this_frame(&c);
                memory.write<uint32_t>(table + kSeen, 0);
                host_sends(object, "call:at:", &block);
                const uint32_t seen = memory.read<uint32_t>(table + kSeen);
                say("called: the guest ran it", num(c.calls));
                say("called: copies", num(c.copies));
                say("called: the host's own ran", num(host_instance_ran));
                say("called: its literal still stands", yes(bridge.standsForNativeBlock(seen)));
                // And the literal the guest was given, called once the call
                // has returned: refused, and the block is not run.
                const uint32_t refused = bridge.deadNativeBlockCalls();
                guest_calls(seen);
                say("called: run afterwards", num(c.calls - 1));
                say("called: refused afterwards", num(bridge.deadNativeBlockCalls() - refused));
                // The next block built at the same place is another block.
                Counts c2;
                block = in_this_frame(&c2);
                memory.write<uint32_t>(table + kSeen, 0);
                host_sends(object, "call:at:", &block);
                say("again: a literal of its own",
                    yes(memory.read<uint32_t>(table + kSeen) != seen));
                say("again: the guest ran it", num(c2.calls));
            }

            // ---- the guest keeps it, each way it can
            struct Keep {
                const char* name;
                const char* method;
                uint32_t fn;
                const char* sel;
            };
            const Keep keeps[] = {
                {"_Block_copy", "keep:at:", copy_trap, nullptr},
                {"objc_retainBlock", "keep:at:", retain_block_trap, nullptr},
                {"objc_retain", "keep:at:", retain_trap, nullptr},
                {"-copy", "send:at:", 0, "copy"},
                {"-retain", "send:at:", 0, "retain"},
            };
            for (const Keep& k : keeps) {
                Counts c;
                Literal block = in_this_frame(&c);
                memory.write<uint32_t>(table + kSeen, 0);
                memory.write<uint32_t>(table + kFn, k.fn);
                memory.write<uint32_t>(table + kSel, k.sel ? bridge.guestSelector(k.sel) : 0);
                host_sends(object, k.method, &block);
                const uint32_t seen = memory.read<uint32_t>(table + kSeen);
                const int during = c.calls;
                // The frame's own block is done with; the copy is what runs.
                block.counts = nullptr;
                block.invoke = nullptr;
                const bool ran = guest_calls(seen) && c.calls == during + 1;
                char line[96];
                snprintf(line, sizeof line, "copies %d, ran %d, stands %s, runs afterwards %s",
                         c.copies, during, yes(bridge.standsForNativeBlock(seen)), yes(ran));
                say((std::string("kept by ") + k.name).c_str(), line);
            }

            // ---- a block already on the heap, which is how Swift passes one
            //
            // Called only: it is the caller's still. The guest can call it
            // for as long as the caller keeps it, a second call with it is
            // handed the same literal, and when the caller lets go the block
            // is destroyed there and then -- which is what Swift checks.
            {
                Counts c;
                Literal block = in_this_frame(&c);
                Literal* heap = static_cast<Literal*>(Block_copy(&block));
                memory.write<uint32_t>(table + kSeen, 0);
                host_sends(object, "call:at:", heap);
                const uint32_t seen = memory.read<uint32_t>(table + kSeen);
                const int during = c.calls;
                const bool ran = guest_calls(seen) && c.calls == during + 1;
                memory.write<uint32_t>(table + kSeen, 0);
                host_sends(object, "call:at:", heap);
                const bool same = memory.read<uint32_t>(table + kSeen) == seen;
                char line[96];
                snprintf(line, sizeof line, "ran %d, runs while it is held %s, the same literal %s",
                         during, yes(ran), yes(same));
                say("a heap block, called", line);
                const int calls = c.calls;
                const uint32_t refused = bridge.deadNativeBlockCalls();
                Block_release(heap);
                const bool stands = bridge.standsForNativeBlock(seen);
                guest_calls(seen);
                snprintf(line, sizeof line, "destroyed %d, stands %s, ran %d, refused %d",
                         c.disposes, yes(stands), c.calls - calls,
                         bridge.deadNativeBlockCalls() - refused);
                say("...and let go of by its caller", line);
            }
            // Kept: the guest's reference is one more, and the caller's
            // letting go leaves the block there.
            {
                Counts c;
                Literal block = in_this_frame(&c);
                Literal* heap = static_cast<Literal*>(Block_copy(&block));
                memory.write<uint32_t>(table + kSeen, 0);
                memory.write<uint32_t>(table + kFn, copy_trap);
                host_sends(object, "keep:at:", heap);
                const uint32_t seen = memory.read<uint32_t>(table + kSeen);
                const int during = c.calls;
                Block_release(heap);
                const bool ran = guest_calls(seen) && c.calls == during + 1;
                char line[96];
                snprintf(line, sizeof line, "destroyed %d, stands %s, runs afterwards %s",
                         c.disposes, yes(bridge.standsForNativeBlock(seen)), yes(ran));
                say("a heap block, kept and let go of", line);
            }

            // ---- a call inside a call
            //
            // The guest's method calls the outer block, whose body is a
            // framework's: it builds a block in its own frame and sends the
            // guest another method with it. When that send returns the inner
            // block's literal is forgotten and the outer's still stands; the
            // outer's goes when its own call returns.
            {
                struct Nest {
                    ObjCBridge* bridge;
                    GuestMemory* memory;
                    void* object;
                    uint32_t table, call_fn;
                    Counts inner;
                    uint32_t outer_literal = 0, inner_literal = 0;
                    bool outer_stood = false, inner_stood = true;
                } nest{&bridge, &memory, object, table, call_fn, {}};
                Counts c;
                Literal outer = in_this_frame(&c);
                outer.with = &nest;
                outer.also = [](Literal* self) {
                    Nest* n = static_cast<Nest*>(self->with);
                    n->outer_literal = n->memory->read<uint32_t>(n->table + kSeen);
                    // In this frame, whatever the outer one has become.
                    Literal inner = *self;
                    inner.isa = _NSConcreteStackBlock;
                    inner.flags = (1 << 25) | (1 << 30);
                    inner.counts = &n->inner;
                    inner.also = nullptr;
                    reinterpret_cast<Taker>(objc_msgSend)(n->object, sel_registerName("call:at:"),
                                                          &inner, n->call_fn);
                    n->inner_literal = n->memory->read<uint32_t>(n->table + kSeen);
                    n->inner_stood = n->bridge->standsForNativeBlock(n->inner_literal);
                    n->outer_stood = n->bridge->standsForNativeBlock(n->outer_literal);
                };
                memory.write<uint32_t>(table + kSeen, 0);
                host_sends(object, "call:at:", &outer);
                char line[96];
                snprintf(line, sizeof line, "ran %d, copies %d, forgotten on its return %s",
                         nest.inner.calls, nest.inner.copies, yes(!nest.inner_stood));
                say("nested: the inner block", line);
                snprintf(line, sizeof line, "ran %d, copies %d, stood meanwhile %s, stands now %s",
                         c.calls, c.copies, yes(nest.outer_stood),
                         yes(bridge.standsForNativeBlock(nest.outer_literal)));
                say("nested: the outer block", line);
                say("nested: two literals",
                    yes(nest.inner_literal && nest.inner_literal != nest.outer_literal));
            }

            // ---- a class method that takes a block
            {
                Counts c;
                Literal block = in_this_frame(&c);
                host_sends((void*)taker, "call:at:", &block);
                char line[96];
                snprintf(line, sizeof line, "the guest ran it %d, the host's own ran %d, copies %d",
                         c.calls, host_class_ran, c.copies);
                say("a class method, by a framework", line);
            }
            return 0;
        }
