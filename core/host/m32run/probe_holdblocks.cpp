// Part of core/host/m32run.cpp: main's probe --holdblocks.
        if (do_holdblocks) {
            hdr("a block with no signature, messaged and held");
            // A menu item of a 2010 game engine takes a block and keeps it in
            // an NSInvocation: it asks the block
            // -methodSignatureForSelector: for a method its own category put
            // on NSObject, makes the invocation, and sets the block as the
            // target. A tap invokes it; the category's method runs with the
            // block as self and calls it. The compiler of that year set the
            // block's signature flag and left the signature null, so nothing
            // here knows what the block takes -- and nothing in that chain
            // needs to: the block is a receiver and then an object somebody
            // holds.
            //
            // A global literal with flags 0x50000000 and a descriptor of
            // {0, 20, 0, 0}, whose invoke is guest code that writes down what
            // it was called with; a method put on NSObject as a guest's
            // category puts one, which writes down its self and _cmd. Then
            // the chain: the guest's send of -methodSignatureForSelector: to
            // the literal, an invocation made from the answer, the guest's
            // -setTarget: of the literal, and -invoke from this side. And
            // what must not change: the same literal where a block is to be
            // called is still nothing, until a selector says its shape.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0E80000u, span = 0x8000u;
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
            const uint32_t back = scratch + 0x7000;
            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            // One call of a trap as the guest makes it; `handled` says whether
            // the bridge answered.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            bool* handled = nullptr) -> uint32_t {
                const uint32_t trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (handled) *handled = false;
                if (idx == UINT32_MAX) return 0;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                const bool ok = bridge.dispatch(probe, idx).handled;
                if (handled) *handled = ok;
                return ok ? probe.cpu().r[0] : 0;
            };
            auto num = [&](const char* what, bool v) {
                printf("  %-58s %d\n", what, v ? 1 : 0);
            };

            // The cell a global block's isa is bound to, or a stack block's
            // where the app has no global block: a literal is told by either.
            uint32_t block_isa = 0;
            for (const char* cell : {"__NSConcreteGlobalBlock", "__NSConcreteStackBlock"}) {
                for (const auto& imp : loader.imports()) {
                    if (!block_isa && imp.symbol == cell && !imp.sites.empty())
                        block_isa = memory.read<uint32_t>(imp.sites.front());
                }
            }
            if (!block_isa) {
                printf("  this app builds no blocks\n");
                return 1;
            }

            // `ldr ip, [pc, #4]; stm ip, {r0, r1}; bx lr; .word cell`: what
            // the code was entered with, written down.
            uint32_t code_at = scratch;
            auto notes = [&](uint32_t cell) {
                const uint32_t at = code_at;
                memory.write<uint32_t>(at, 0xe59fc004u);
                memory.write<uint32_t>(at + 4, 0xe88c0003u);
                memory.write<uint32_t>(at + 8, 0xe12fff1eu);
                memory.write<uint32_t>(at + 12, cell);
                code_at += 16;
                return at;
            };
            const uint32_t invoke_cell = scratch + 0x200, method_cell = scratch + 0x210;
            const uint32_t invoke_fn = notes(invoke_cell), method_fn = notes(method_cell);
            noteCodeCopiedOutOfAnImage(scratch, code_at - scratch);
            for (uint32_t fn = scratch; fn < code_at; fn += 16) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                if (probe.callPointer(fn, {0, 0}, 1000) != StopReason::Returned) {
                    printf("  the guest's code at %#x did not run\n", fn);
                    return 1;
                }
            }
            const uint32_t desc = scratch + 0x240;
            memory.write<uint32_t>(desc, 0);
            memory.write<uint32_t>(desc + 4, 20);
            auto literal = [&](uint32_t at) {
                memory.write<uint32_t>(at, block_isa);
                memory.write<uint32_t>(at + 4, 0x50000000u);  // global, "has a signature"
                memory.write<uint32_t>(at + 8, 0);
                memory.write<uint32_t>(at + 12, invoke_fn);
                memory.write<uint32_t>(at + 16, desc);
                return at;
            };
            const uint32_t lit = literal(scratch + 0x280);
            const uint32_t other = literal(scratch + 0x2c0);
            num("the literal is a block of the guest's (1)", bridge.isGuestBlockLiteral(lit));

            // Where a block is to be called and nobody knows its shape, it is
            // still nothing.
            num("to be called, with no shape known: nothing (1)",
                bridge.blockFor(other, nullptr) == nullptr);

            // The category's method, on NSObject as a guest's is.
            call("_class_addMethod", {bridge.handleFor((void*)objc_getClass("NSObject")),
                                      bridge.guestSelector("ios32HoldBlockProbe:"), method_fn,
                                      text("v12@0:4@8")});

            using Send = void* (*)(void*, SEL);
            using Send1 = void* (*)(void*, SEL, void*);
            using Count = unsigned long (*)(void*, SEL);

            // The guest asks its block for the method's signature.
            bool answered = false;
            const uint32_t sig_h =
                call("_objc_msgSend", {lit, bridge.guestSelector("methodSignatureForSelector:"),
                                       bridge.guestSelector("ios32HoldBlockProbe:")},
                     &answered);
            void* sig = answered && sig_h ? bridge.objectFor(sig_h) : nullptr;
            num("-methodSignatureForSelector: is answered (1)", answered && sig);
            num("...with the category method's three arguments (1)",
                sig && reinterpret_cast<Count>(objc_msgSend)(
                           sig, sel_registerName("numberOfArguments")) == 3);
            // And for a method every object has.
            const uint32_t desc_sig_h =
                call("_objc_msgSend", {lit, bridge.guestSelector("methodSignatureForSelector:"),
                                       bridge.guestSelector("description")},
                     &answered);
            void* desc_sig = answered && desc_sig_h ? bridge.objectFor(desc_sig_h) : nullptr;
            num("...and NSObject's own, two (1)",
                desc_sig && reinterpret_cast<Count>(objc_msgSend)(
                                desc_sig, sel_registerName("numberOfArguments")) == 2);

            // The invocation, its target set by the guest.
            void* inv = sig ? reinterpret_cast<Send1>(objc_msgSend)(
                                  (void*)objc_getClass("NSInvocation"),
                                  sel_registerName("invocationWithMethodSignature:"), sig)
                            : nullptr;
            void* target = nullptr;
            if (inv) {
                reinterpret_cast<void (*)(void*, SEL, SEL)>(objc_msgSend)(
                    inv, sel_registerName("setSelector:"),
                    sel_registerName("ios32HoldBlockProbe:"));
                call("_objc_msgSend",
                     {bridge.handleFor(inv), bridge.guestSelector("setTarget:"), lit}, &answered);
                target = reinterpret_cast<Send>(objc_msgSend)(inv, sel_registerName("target"));
            }
            const uint8_t* const t8 = static_cast<const uint8_t*>(target);
            const bool host_object =
                target && !(t8 >= memory.base() && t8 < memory.base() + GuestMemory::kAddressSpace);
            num("-setTarget: holds an object of this side's (1)", host_object);
            // Under NSObject and not NSBlock: today's -[NSInvocation invoke]
            // calls a block target through its invoke and sends nothing.
            num("...that is not an NSBlock (1)",
                host_object && !reinterpret_cast<bool (*)(void*, SEL, void*)>(objc_msgSend)(
                                   target, sel_registerName("isKindOfClass:"),
                                   (void*)objc_getClass("NSBlock")));
            num("...which is the guest's literal again (1)",
                host_object && bridge.guestBlockBody(target) == lit &&
                    bridge.handleFor(target) == lit);

            // -invoke: the wrapper is sent the category's method, which runs
            // with the literal as self and its own selector as _cmd.
            if (host_object) {
                void* sender = (void*)objc_getClass("NSObject");
                reinterpret_cast<void (*)(void*, SEL, void*, long)>(objc_msgSend)(
                    inv, sel_registerName("setArgument:atIndex:"), &sender, 2l);
                reinterpret_cast<Send>(objc_msgSend)(inv, sel_registerName("invoke"));
            }
            num("-invoke runs the category's method on the literal (1)",
                host_object && memory.read<uint32_t>(method_cell) == lit &&
                    memory.read<uint32_t>(method_cell + 4) ==
                        bridge.guestSelector("ios32HoldBlockProbe:"));
            num("...and does not call the block (1)", memory.read<uint32_t>(invoke_cell) == 0);

            // Called from this side as a block, with an argument nobody
            // declared: the guest's invoke gets the block.
            if (host_object) {
                struct Block {
                    void* isa;
                    int flags, reserved;
                    void (*invoke)(void*, void*);
                };
                auto* blk = static_cast<Block*>(target);
                blk->invoke(blk, blk);
            }
            num("called as a block, the invoke gets the literal (1)",
                host_object && memory.read<uint32_t>(invoke_cell) == lit);

            // Still nothing where it is to be called with no shape known; and
            // a block of the table's shape once a selector that takes one is
            // the one asking.
            num("held, and to be called with no shape known: nothing (1)",
                bridge.blockFor(lit, nullptr) == nullptr);
            void* shaped = bridge.blockFor(lit, "enumerateKeysAndObjectsUsingBlock:");
            num("a selector that says its shape gets a block (1)",
                shaped && shaped != target &&
                    !strcmp(object_getClassName((id)shaped), "__NSGlobalBlock__") &&
                    bridge.guestBlockBody(shaped) == lit);
            num("...which is the literal's wrapper from then on (1)",
                shaped && bridge.blockFor(lit, nullptr) == shaped);
            return 0;
        }
