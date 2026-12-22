// Part of core/host/m32run.cpp: main's probe --guestbytes.
        if (do_guestbytes) {
            hdr("bytes that are an object only to the guest");
            // A guest may write the address of one of its own classes into
            // bytes it laid out itself and send them a message: libobjc reads
            // the isa and runs the class's method with the bytes as self. The
            // blocks runtimes apps carried before the system had one make
            // every literal that way. Three classes are laid out here as an
            // image lays them out -- one with methods and no ivars, one that
            // holds a property, one with an ivar -- and bytes are sent what a
            // guest sends them: a method of the class's own, what NSObject
            // answers from the isa alone, something only an object could
            // answer; then the same with the isa a copy of the class record,
            // with a zero after the isa in the heap and in a frame, through
            // objc_setProperty, and through _Block_copy.
            //
            // With IOS32_GUEST_BYTES_SEND=0 every one of them is what it was
            // before, which is the other half of the comparison.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0D00000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            const uint32_t stack_top = scratch + span - 256;
            const uint32_t back = scratch + 0x7000;  // where the guest would go on

            // The methods, in ARM: each reads self as the struct it is.
            //   +0x00 probeWord       ldr r0, [r0, #4]; bx lr
            //   +0x10 copyWithZone:   ldr r0, [r0, #8]; bx lr
            //   +0x20 retain          ldr r1, [r0, #4]; add r1, r1, #1; str r1, [r0, #4]; bx lr
            //   +0x30 release         ldr r1, [r0, #4]; sub r1, r1, #1; str r1, [r0, #4]; bx lr
            const uint32_t code = scratch;
            const uint32_t kCode[][4] = {
                {0xe5900004u, 0xe12fff1eu, 0, 0},
                {0xe5900008u, 0xe12fff1eu, 0, 0},
                {0xe5901004u, 0xe2811001u, 0xe5801004u, 0xe12fff1eu},
                {0xe5901004u, 0xe2411001u, 0xe5801004u, 0xe12fff1eu},
            };
            for (uint32_t f = 0; f < 4; ++f)
                for (uint32_t w = 0; w < 4; ++w)
                    memory.write<uint32_t>(code + f * 16 + w * 4, kCode[f][w]);
            noteCodeCopiedOutOfAnImage(code, 0x100);

            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
                            std::initializer_list<uint32_t> stack,
                            std::string* why) -> uint32_t {
                uint32_t trap = 0;
                for (const auto& imp : loader.imports()) {
                    if (imp.symbol == sym) trap = imp.trap_addr;
                }
                if (!trap) trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (why) why->clear();
                if (!trap || idx == UINT32_MAX) {
                    if (why) *why = std::string("no trap for ") + sym;
                    return 0;
                }
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                uint32_t at = 0;
                for (uint32_t v : stack) memory.write<uint32_t>(stack_top + (at++) * 4, v);
                at = 0;
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    if (why) *why = br.error;
                    return 0;
                }
                return probe.cpu().r[0];
            };

            // A class as an image holds one: class_t, its metaclass, and a
            // class_ro_t each, the superclass a handle as the binding of an
            // imported class leaves it.
            struct Method3 { const char* name; const char* types; uint32_t imp; };
            uint32_t rec_at = scratch + 0x1000;
            auto record = [&](uint32_t bytes) {
                const uint32_t at = rec_at;
                rec_at += (bytes + 7) & ~7u;
                return at;
            };
            auto make_class = [&](const char* name, std::initializer_list<Method3> methods,
                                  uint32_t* ivar_offset_cell) {
                const uint32_t name_at = text(name);
                // 128 bytes a record, so that a guest's copy of one reads
                // nothing that is not its own.
                const uint32_t cls = record(128), meta = record(128);
                const uint32_t ro = record(40), mro = record(40);
                uint32_t list = 0;
                if (methods.size()) {
                    list = record(8 + 12 * static_cast<uint32_t>(methods.size()));
                    memory.write<uint32_t>(list, 12);
                    memory.write<uint32_t>(list + 4, static_cast<uint32_t>(methods.size()));
                    uint32_t i = 0;
                    for (const Method3& m : methods) {
                        memory.write<uint32_t>(list + 8 + i * 12, text(m.name));
                        memory.write<uint32_t>(list + 12 + i * 12, text(m.types));
                        memory.write<uint32_t>(list + 16 + i * 12, m.imp);
                        ++i;
                    }
                }
                uint32_t ivars = 0;
                if (ivar_offset_cell) {
                    *ivar_offset_cell = record(4);
                    memory.write<uint32_t>(*ivar_offset_cell, 4);
                    ivars = record(8 + 20);
                    memory.write<uint32_t>(ivars, 20);
                    memory.write<uint32_t>(ivars + 4, 1);
                    memory.write<uint32_t>(ivars + 8, *ivar_offset_cell);
                    memory.write<uint32_t>(ivars + 12, text("held"));
                    memory.write<uint32_t>(ivars + 16, text("@"));
                    memory.write<uint32_t>(ivars + 20, 2);
                    memory.write<uint32_t>(ivars + 24, 4);
                }
                const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
                const uint32_t root_meta =
                    bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, root);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, root_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, 4);                       // instanceStart
                memory.write<uint32_t>(ro + 8, ivar_offset_cell ? 8 : 4);  // instanceSize
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(ro + 20, list);
                memory.write<uint32_t>(ro + 28, ivars);
                memory.write<uint32_t>(mro, 1);                          // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                std::string why;
                call("_objc_readClassPair", {cls}, {}, &why);
                if (!why.empty()) printf("  objc_readClassPair: %s\n", why.c_str());
                return cls;
            };
            const uint32_t own = make_class(
                "Ios32ProbeOwnBytes",
                {{"probeWord", "I8@0:4", code + 0x00},
                 {"copyWithZone:", "@12@0:4^{_NSZone=}8", code + 0x10},
                 {"retain", "@8@0:4", code + 0x20},
                 {"release", "v8@0:4", code + 0x30}},
                nullptr);
            uint32_t held_cell = 0, other_cell = 0;
            const uint32_t holder = make_class("Ios32ProbeOwnBytesHolder", {}, &held_cell);
            const uint32_t with_ivar = make_class(
                "Ios32ProbeOwnBytesWithIvar", {{"probeWord", "I8@0:4", code + 0x00}}, &other_cell);
            Class own_host = (Class)bridge.objectFor(own);
            auto say = [](const char* what, const std::string& value) {
                printf("  %-34s %s\n", what, value.c_str());
            };
            auto hex = [](uint32_t v) {
                char buf[16];
                snprintf(buf, sizeof buf, "%#x", v);
                return std::string(buf);
            };
            if (!own_host || !bridge.objectFor(holder) || !bridge.objectFor(with_ivar)) {
                say("the classes", "could not be made");
                return 1;
            }
            say("the classes", "made");
            say("such sends are answered", bridge.guestBytesSendWanted() ? "yes" : "no");

            // Bytes of the guest's own: the class, then three words that are
            // whatever the guest keeps there.
            uint32_t bytes_at = scratch + 0x3000;
            auto bytes = [&](uint32_t isa, uint32_t w1, uint32_t w2) {
                const uint32_t at = bytes_at;
                bytes_at += 32;
                memory.write<uint32_t>(at, isa);
                memory.write<uint32_t>(at + 4, w1);
                memory.write<uint32_t>(at + 8, w2);
                memory.write<uint32_t>(at + 12, code);
                return at;
            };
            // One send, and what became of it: entered a method of the
            // guest's on the bytes (which is then run), answered here, or
            // declined.
            auto sent = [&](uint32_t receiver, const char* sel, uint32_t arg = 0) {
                const uint64_t before = bridge.guestBytesSends();
                std::string why;
                const uint32_t r0 = call("_objc_msgSend",
                                         {receiver, bridge.guestSelector(sel), arg}, {}, &why);
                if (!why.empty()) {
                    // Without the addresses, which are this run's.
                    const size_t at = why.find("is guest bytes");
                    const size_t from = why.find(" (from");
                    const size_t tail = why.find("; its isa is");
                    std::string short_why = at == std::string::npos ? why : why.substr(at);
                    if (at != std::string::npos && from != std::string::npos)
                        short_why = why.substr(at, from - at) +
                                    (tail == std::string::npos ? "" : why.substr(tail));
                    return "declined: " + short_why;
                }
                const uint32_t pc = probe.cpu().pc();
                if (pc == back) return "answered here " + hex(r0);
                if (bridge.guestBytesSends() == before)
                    return "entered " + hex(pc) + " as an instance";
                const bool self_is_bytes = probe.cpu().r[0] == receiver;
                const std::vector<uint32_t> args = {probe.cpu().r[0], probe.cpu().r[1],
                                                    probe.cpu().r[2], probe.cpu().r[3]};
                probe.cpu().sp() = stack_top;
                const StopReason r = probe.callPointer(pc, args, 1000);
                return std::string("the guest's method at +") + hex(pc - code) +
                       (self_is_bytes ? ", self the bytes" : ", self something else") +
                       (r == StopReason::Returned ? ", answered " + hex(probe.cpu().r[0])
                                                  : std::string(", did not return"));
            };

            const uint32_t plain = bytes(own, 0x22000000u, 0);
            say("a method of the class's own", sent(plain, "probeWord"));
            say("retain", sent(plain, "retain"));
            say("...the count in the bytes after", hex(memory.read<uint32_t>(plain + 4)));
            say("release", sent(plain, "release"));
            say("...and after the release", hex(memory.read<uint32_t>(plain + 4)));
            say("the isa is still the guest's", memory.read<uint32_t>(plain) == own ? "yes" : "no");

            // What NSObject answers from the isa and the address.
            say("self", sent(plain, "self") == "answered here " + hex(plain) ? "itself" : "not itself");
            say("autorelease",
                sent(plain, "autorelease") == "answered here " + hex(plain) ? "itself" : "not itself");
            say("class", sent(plain, "class") == "answered here " + hex(own) ? "its class"
                                                                               : "something else");
            say("isKindOfClass: its class", sent(plain, "isKindOfClass:", own));
            say("isKindOfClass: NSObject",
                sent(plain, "isKindOfClass:", bridge.handleFor((void*)objc_getClass("NSObject"))));
            say("isKindOfClass: NSString",
                sent(plain, "isKindOfClass:", bridge.handleFor((void*)objc_getClass("NSString"))));
            say("isMemberOfClass: NSObject",
                sent(plain, "isMemberOfClass:", bridge.handleFor((void*)objc_getClass("NSObject"))));
            say("respondsToSelector: its own",
                sent(plain, "respondsToSelector:", bridge.guestSelector("probeWord")));
            say("respondsToSelector: nobody's",
                sent(plain, "respondsToSelector:", bridge.guestSelector("ios32ProbeNoSuchThing")));
            // And what only an object could answer.
            say("description", sent(plain, "description"));

            // The isa a cell the guest copied the class record into.
            const uint32_t cell = record(128);
            memcpy(memory.host(cell), memory.host(own), 128);
            const uint32_t through_copy = bytes(cell, 0x40000000u, 0);
            say("the isa a copy of the record", sent(through_copy, "probeWord"));
            // A class with an ivar: its methods would read it from the
            // wrong place.
            say("a class with an ivar", sent(bytes(with_ivar, 0x22000000u, 0), "probeWord"));

            // A zero after the isa. In the heap that is an instance made by
            // hand, and is made one; in a frame it is a literal's flags.
            const uint32_t zeroed = bytes(own, 0, 0);
            say("a zero after the isa", sent(zeroed, "probeWord"));
            say("...its isa afterwards",
                memory.read<uint32_t>(zeroed) == own ? "the guest's" : "the host's");
            const uint32_t frame = ios32::kGuestStackTop - 0x6000;
            memset(memory.host(frame), 0, 0x200);
            memory.write<uint32_t>(frame, own);
            memory.write<uint32_t>(frame + 12, code);
            say("a zero after the isa, in a frame", sent(frame, "probeWord"));
            say("...the frame's isa afterwards",
                memory.read<uint32_t>(frame) == own ? "the guest's" : "the host's");

            // objc_setProperty, which sends the value -copyWithZone: or
            // -retain and what the slot held -release. The bytes' third word
            // is what -copyWithZone: answers.
            {
                std::string why;
                const uint32_t made = call("_objc_msgSend",
                                           {holder, bridge.guestSelector("alloc")}, {}, &why);
                const uint32_t slot_off = memory.read<uint32_t>(held_cell);
                if (!made || !why.empty() || !memory.isMapped(made)) {
                    say("a holder", "could not be made: " + why);
                } else if (slot_off < 8 || slot_off > 64) {
                    // The ivar has to have been moved past the host's isa.
                    say("a holder", "has its ivar at +" + hex(slot_off));
                } else {
                    const uint32_t first_copy = bytes(own, 1, 0);
                    const uint32_t second = bytes(own, 1, 0);
                    const uint32_t literal = frame + 0x40;
                    memory.write<uint32_t>(literal, own);
                    memory.write<uint32_t>(literal + 4, 0x22000000u);
                    memory.write<uint32_t>(literal + 8, first_copy);
                    memory.write<uint32_t>(literal + 12, code);
                    call("_objc_setProperty", {made, 0, slot_off, literal}, {0, 1}, &why);
                    const uint32_t kept = memory.read<uint32_t>(made + slot_off);
                    say("a copy property given the bytes",
                        !why.empty()          ? "declined: " + why
                        : kept == first_copy  ? "holds what -copyWithZone: answered"
                        : kept == literal     ? "holds the bytes it was given"
                                              : "holds " + hex(kept));
                    call("_objc_setProperty", {made, 0, slot_off, second}, {0, 0}, &why);
                    say("a retain property given others",
                        std::string(memory.read<uint32_t>(made + slot_off) == second
                                        ? "holds them" : "holds something else") +
                            "; their count " + hex(memory.read<uint32_t>(second + 4)) +
                            ", the count of what it held " +
                            hex(memory.read<uint32_t>(first_copy + 4)));
                }
            }

            // _Block_copy, which is told the word is a block and never reads
            // its isa: a literal in a frame whose class is the guest's own
            // is moved to the heap like any other. Twenty-four bytes, one
            // captured word.
            {
                const uint32_t desc = record(16);
                memory.write<uint32_t>(desc + 4, 24);
                const uint32_t literal = frame + 0x80;
                memory.write<uint32_t>(literal, own);
                memory.write<uint32_t>(literal + 4, 0x40000000u);
                memory.write<uint32_t>(literal + 8, 0);
                memory.write<uint32_t>(literal + 12, code);
                memory.write<uint32_t>(literal + 16, desc);
                memory.write<uint32_t>(literal + 20, 0x5a5a5a5au);
                uint32_t asked = literal;
                const bool on_spec = bridge.blockCopyForGuest(literal, &asked);
                say("such a literal, only asked about",
                    on_spec ? "copied" : "not a block this side copies");
                std::string why;
                const uint32_t copy = call("__Block_copy", {literal}, {}, &why);
                say("_Block_copy of it",
                    !why.empty()      ? "declined: " + why
                    : copy == literal ? "the literal itself, still in its frame"
                    : !memory.isMapped(copy) ? "an unmapped word"
                    : std::string("moved to the heap; its isa ") +
                          (memory.read<uint32_t>(copy) == own ? "the guest's" : "something else") +
                          ", captured " + hex(memory.read<uint32_t>(copy + 20)));
                if (why.empty() && copy != literal && memory.isMapped(copy))
                    say("...and a send to the copy", sent(copy, "probeWord"));
            }
            return 0;
        }
