// Part of core/host/m32run.cpp: main's probe --isawrite.
        if (do_isawrite) {
            hdr("an isa the guest wrote into its own instance");
            // 32-bit manual-retain code could write `self->isa = X`, and on
            // the device that reclassed the object: an isa was one pointer.
            // An initialiser that picks the class of what it is initialising
            // does exactly that, and messages the result next. Here the
            // instance's isa is the host's, eight bytes, and the store
            // replaces its low half; the first send after it is where the
            // store is given its meaning.
            //
            // Two pairs of classes, a base with an ivar and a subclass with
            // none of its own: one pair laid out as an image holds classes,
            // whose word to the guest is the class_t's address, and one made
            // at run time, whose word is a handle. An instance of the base is
            // retained once, has the subclass's word written over the first
            // four bytes of its isa as a guest's `str` writes it, and is sent
            // what a guest sends. Then the words that must still be refused:
            // a metaclass, a class the block is too small for, and the same
            // store into bytes that are no instance of this session's.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0D80000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            const uint32_t stack_top = scratch + span - 256;
            const uint32_t back = scratch + 0x7000;  // where the guest would go on

            uint32_t text_at = scratch + 0x400;
            auto text = [&](const char* s) {
                const uint32_t at = text_at;
                memcpy(memory.host(at), s, strlen(s) + 1);
                text_at += (static_cast<uint32_t>(strlen(s)) + 4) & ~3u;
                return at;
            };
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs,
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
                for (uint32_t v : regs) probe.cpu().r[at++] = v;
                probe.cpu().lr() = back;
                probe.cpu().pc() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    if (why) *why = br.error.empty() ? "declined" : br.error;
                    return 0;
                }
                return probe.cpu().r[0];
            };

            // A class as an image holds one; see --guestbytes. `super` and
            // `super_meta` are the words an image's record holds for them:
            // a handle for a framework's class, an address for its own.
            uint32_t rec_at = scratch + 0x1000;
            auto record = [&](uint32_t bytes) {
                const uint32_t at = rec_at;
                rec_at += (bytes + 7) & ~7u;
                return at;
            };
            const uint32_t root = bridge.handleFor((void*)objc_getClass("NSObject"));
            const uint32_t root_meta =
                bridge.handleFor((void*)object_getClass((id)objc_getClass("NSObject")));
            auto image_class = [&](const char* name, uint32_t super, uint32_t super_meta,
                                   uint32_t start, uint32_t ivar_count) {
                const uint32_t name_at = text(name);
                const uint32_t cls = record(128), meta = record(128);
                const uint32_t ro = record(40), mro = record(40);
                uint32_t ivars = 0;
                if (ivar_count) {
                    ivars = record(8 + 20 * ivar_count);
                    memory.write<uint32_t>(ivars, 20);
                    memory.write<uint32_t>(ivars + 4, ivar_count);
                    for (uint32_t i = 0; i < ivar_count; ++i) {
                        const uint32_t cell = record(4);
                        memory.write<uint32_t>(cell, start + 4 * i);
                        char ivar_name[16];
                        snprintf(ivar_name, sizeof ivar_name, "word%u", i);
                        memory.write<uint32_t>(ivars + 8 + 20 * i, cell);
                        memory.write<uint32_t>(ivars + 12 + 20 * i, text(ivar_name));
                        memory.write<uint32_t>(ivars + 16 + 20 * i, text("I"));
                        memory.write<uint32_t>(ivars + 20 + 20 * i, 2);
                        memory.write<uint32_t>(ivars + 24 + 20 * i, 4);
                    }
                }
                memory.write<uint32_t>(cls, meta);
                memory.write<uint32_t>(cls + 4, super);
                memory.write<uint32_t>(cls + 16, ro);
                memory.write<uint32_t>(meta, root_meta);
                memory.write<uint32_t>(meta + 4, super_meta);
                memory.write<uint32_t>(meta + 16, mro);
                memory.write<uint32_t>(ro + 4, start);                   // instanceStart
                memory.write<uint32_t>(ro + 8, start + 4 * ivar_count);  // instanceSize
                memory.write<uint32_t>(ro + 16, name_at);
                memory.write<uint32_t>(ro + 28, ivars);
                memory.write<uint32_t>(mro, 1);                          // RO_META
                memory.write<uint32_t>(mro + 4, 20);
                memory.write<uint32_t>(mro + 8, 20);
                memory.write<uint32_t>(mro + 16, name_at);
                std::string why;
                call("_objc_readClassPair", {cls}, &why);
                if (!why.empty()) printf("  objc_readClassPair: %s\n", why.c_str());
                return cls;
            };
            auto runtime_class = [&](const char* name, uint32_t super, uint32_t ivar_count) {
                std::string why;
                const uint32_t cls = call("_objc_allocateClassPair", {super, text(name), 0}, &why);
                for (uint32_t i = 0; cls && i < ivar_count; ++i) {
                    char ivar_name[16];
                    snprintf(ivar_name, sizeof ivar_name, "word%u", i);
                    call("_class_addIvar", {cls, text(ivar_name), 4, 2, text("I")}, &why);
                }
                if (cls) call("_objc_registerClassPair", {cls}, &why);
                return cls;
            };

            auto say = [](const char* what, const std::string& value) {
                printf("  %-40s %s\n", what, value.c_str());
            };
            // One send and what became of it. Every selector here is
            // NSObject's, so an answered one has come back already.
            auto sent = [&](uint32_t receiver, const char* sel, uint32_t* out) {
                std::string why;
                const uint32_t r0 =
                    call("_objc_msgSend", {receiver, bridge.guestSelector(sel)}, &why);
                if (out) *out = r0;
                if (why.empty()) return std::string("answered");
                // Without the addresses, which are this run's.
                const size_t at = why.find("is guest bytes");
                return "refused: " + (at == std::string::npos ? why : why.substr(at, 14));
            };

            struct Pair {
                const char* how;
                uint32_t base, sub, longer, meta_word;
            };
            Pair pairs[2];
            {
                const uint32_t base = image_class("Ios32IsaWriteNode", root, root_meta, 4, 1);
                const uint32_t base_meta = memory.read<uint32_t>(base);
                const uint32_t sub = image_class("Ios32IsaWriteElement", base, base_meta, 8, 0);
                const uint32_t longer = image_class("Ios32IsaWriteLonger", base, base_meta, 8, 12);
                pairs[0] = {"an image's class", base, sub, longer, memory.read<uint32_t>(sub)};
            }
            {
                const uint32_t base = runtime_class("Ios32IsaWriteMadeNode", root, 1);
                const uint32_t sub = runtime_class("Ios32IsaWriteMadeElement", base, 0);
                const uint32_t longer = runtime_class("Ios32IsaWriteMadeLonger", base, 12);
                void* sub_host = sub ? bridge.objectFor(sub) : nullptr;
                const uint32_t meta = sub_host
                    ? bridge.handleFor((void*)object_getClass((id)sub_host)) : 0;
                pairs[1] = {"a class made at run time", base, sub, longer, meta};
            }

            // An instance of a pair's base, made as a guest makes one.
            auto instance_of = [&](const Pair& p) -> uint32_t {
                std::string why;
                uint32_t made = call("_objc_msgSend", {p.base, bridge.guestSelector("alloc")}, &why);
                if (made && why.empty())
                    made = call("_objc_msgSend", {made, bridge.guestSelector("init")}, &why);
                return made && why.empty() && memory.isMapped(made) ? made : 0;
            };
            // Which of its pair's classes an instance is, read off the isa by
            // the runtime -- which is safe only where the send was answered.
            auto class_now = [&](const Pair& p, uint32_t obj) {
                Class c = object_getClass((id)memory.host(obj));
                return std::string(c == (Class)bridge.objectFor(p.sub)    ? "the subclass"
                                   : c == (Class)bridge.objectFor(p.base) ? "the base"
                                                                          : "something else");
            };
            auto made_all = [&](const Pair& p) {
                return p.base && p.sub && p.longer && bridge.objectFor(p.base) &&
                       bridge.objectFor(p.sub) && bridge.objectFor(p.longer);
            };

            for (const Pair& p : pairs) {
                printf(" %s\n", p.how);
                if (!made_all(p)) {
                    say("the classes", "could not be made");
                    continue;
                }
                say("the classes", "made");
                // What a guest's `str r0, [r4]` does to the instance, and
                // what the instance is after one send.
                auto instance = [&] { return instance_of(p); };
                auto is_now = [&](uint32_t obj) { return class_now(p, obj); };
                Class base_host = (Class)bridge.objectFor(p.base);

                const uint32_t obj = instance();
                if (!obj) {
                    say("an instance", "could not be made");
                    continue;
                }
                uint32_t count_before = 0, count_after = 0, cls_word = 0;
                sent(obj, "retain", nullptr);
                sent(obj, "retainCount", &count_before);
                // Its ivar, wherever past the host's isa it was put.
                Ivar word0 = class_getInstanceVariable(base_host, "word0");
                const uint32_t ivar_at = word0 ? static_cast<uint32_t>(ivar_getOffset(word0)) : 0;
                if (ivar_at) memory.write<uint32_t>(obj + ivar_at, 0x5eed5eedu);
                memory.write<uint32_t>(obj, p.sub);
                say("the first send after the store", sent(obj, "autorelease", &cls_word));
                say("...which answers", cls_word == obj ? "the instance" : "something else");
                const std::string asked = sent(obj, "class", &cls_word);
                say("-class", asked != "answered" ? asked
                              : cls_word == p.sub  ? "the subclass"
                              : cls_word == p.base ? "the base" : "something else");
                if (asked == "answered") {
                    say("the runtime's class of it", is_now(obj));
                    sent(obj, "retainCount", &count_after);
                    char counts[48];
                    snprintf(counts, sizeof counts, "%u then %u", count_before, count_after);
                    say("its retain count, before and after", counts);
                    say("its ivar",
                        ivar_at && memory.read<uint32_t>(obj + ivar_at) == 0x5eed5eedu
                            ? "kept" : "lost");
                    // And back again, which the same initialiser may do.
                    memory.write<uint32_t>(obj, p.base);
                    say("the base written back", sent(obj, "self", nullptr));
                    say("...the runtime's class of it", is_now(obj));
                }

                // The words that are no class an instance can be given.
                if (const uint32_t other = instance()) {
                    memory.write<uint32_t>(other, p.meta_word);
                    say("a metaclass written", sent(other, "self", nullptr));
                }
                if (const uint32_t other = instance()) {
                    memory.write<uint32_t>(other, p.longer);
                    say("a class longer than the block", sent(other, "self", nullptr));
                }
                // The same eight bytes where no instance is: the subclass's
                // word and the top of a host isa, in memory of the guest's.
                const uint32_t bytes = record(32);
                memory.write<uint32_t>(bytes, p.sub);
                memory.write<uint32_t>(bytes + 4, memory.read<uint32_t>(obj + 4));
                say("the same words where no instance is", sent(bytes, "self", nullptr));
            }

            // The same stores, where the word each leaves names a metaclass.
            //
            // The store leaves the guest's word in the low half and, in the
            // high half, what the host's isa kept there: the count, and the
            // top of the class the instance had. Read as one word that is a
            // host address nobody chose, and now and then -- one run in a few
            // hundred, on the Mac's malloc -- the address holds a metaclass
            // pointer, as the last word of a metaclass's class_rw_t does. A
            // class read out of the word then has the shape of a class there.
            // Here it does every time: a page is put where the word will
            // point, a metaclass pointer is written where its class bits name,
            // and the class bits of the instance's high half are set to match
            // before the store. The high half is k: above what malloc
            // reserves and inside the bits an isa keeps its class in, and the
            // next k where the place is taken.
            const uintptr_t class_mask = ios32::findIsaClassMask().mask;
            const uint64_t class_high = class_mask & 0xffffffff00000000ull;
            uint64_t next_k = 0x100;
            auto plant = [&](uint32_t word) -> uint64_t {
                const uint64_t window = reinterpret_cast<uintptr_t>(memory.base());
                for (; (next_k << 32) <= class_high; ++next_k) {
                    const uint64_t at = ((next_k << 32) | word) & class_mask;
                    mach_vm_address_t page = at & ~static_cast<uint64_t>(vm_page_size - 1);
                    if (page < window + GuestMemory::kAddressSpace && page + vm_page_size > window)
                        continue;
                    if (mach_vm_allocate(mach_task_self(), &page, vm_page_size, VM_FLAGS_FIXED) !=
                        KERN_SUCCESS)
                        continue;
                    const uintptr_t meta = reinterpret_cast<uintptr_t>(objc_getMetaClass("NSObject"));
                    memcpy(reinterpret_cast<void*>(static_cast<uintptr_t>(at)), &meta, sizeof meta);
                    return next_k++;
                }
                return 0;
            };
            // The guest's store, after the class bits of the high half have
            // been made k. Said first, so that whatever has been said is
            // still there if the send after it ends the process.
            auto store_over = [&](uint32_t obj, uint32_t word, uint64_t k) {
                uint64_t isa = 0;
                memcpy(&isa, memory.host(obj), sizeof isa);
                isa = (isa & ~class_high) | (k << 32);
                memcpy(memory.host(obj), &isa, sizeof isa);
                memory.write<uint32_t>(obj, word);
                fflush(stdout);
            };
            for (const Pair& p : pairs) {
                printf(" %s, a metaclass where the word points\n", p.how);
                const uint32_t obj = made_all(p) ? instance_of(p) : 0;
                const uint64_t k = obj ? plant(p.sub) : 0;
                if (!k) {
                    say("the page", obj ? "could not be planted" : "no instance");
                    continue;
                }
                say("the page", "planted");
                uint64_t was = 0;
                memcpy(&was, memory.host(obj), sizeof was);
                say("its isa", (was & 1) ? "packed" : "a plain pointer");
                uint32_t cls_word = 0;
                sent(obj, "retain", nullptr);
                store_over(obj, p.sub, k);
                say("the first send after the store", sent(obj, "autorelease", &cls_word));
                say("...which answers", cls_word == obj ? "the instance" : "something else");
                const std::string asked = sent(obj, "class", &cls_word);
                say("-class", asked != "answered" ? asked
                              : cls_word == p.sub  ? "the subclass"
                              : cls_word == p.base ? "the base" : "something else");
                if (asked == "answered") say("the runtime's class of it", class_now(p, obj));
                const struct {
                    const char* what;
                    uint32_t word;
                } refused[] = {{"a metaclass written", p.meta_word},
                               {"a class longer than the block", p.longer}};
                for (const auto& r : refused) {
                    const uint32_t other = instance_of(p);
                    const uint64_t at = other ? plant(r.word) : 0;
                    if (!at) {
                        say(r.what, other ? "could not be planted" : "no instance");
                        continue;
                    }
                    store_over(other, r.word, at);
                    say(r.what, sent(other, "self", nullptr));
                }
                // The same eight bytes where no instance is, as above: the
                // subclass's word below the top of a host isa, here one whose
                // class bits are a planted k. Nothing tells these from guest
                // bytes but what a class read out of them says.
                {
                    const uint32_t bytes = record(32);
                    const uint64_t at = plant(p.sub);
                    if (!at) {
                        say("the same words where no instance is", "could not be planted");
                    } else {
                        const uint32_t top = memory.read<uint32_t>(obj + 4);
                        memory.write<uint32_t>(bytes, p.sub);
                        memory.write<uint32_t>(bytes + 4, static_cast<uint32_t>(
                                                           (top & ~(class_high >> 32)) | at));
                        fflush(stdout);
                        say("the same words where no instance is", sent(bytes, "self", nullptr));
                    }
                }
                // And an instance whose isa is a plain pointer, which the
                // runtime gives the instances of a class that needs one: the
                // store leaves the top of the class above the guest's word
                // and nothing else, so it looks like any isa until a class is
                // read out of it and found to be none.
                if (const uint32_t plain = instance_of(p)) {
                    const uint64_t at = plant(p.sub);
                    const uint64_t raw = reinterpret_cast<uintptr_t>(
                        object_getClass((id)memory.host(plain)));
                    memcpy(memory.host(plain), &raw, sizeof raw);
                    if (!at) {
                        say("a plain pointer isa stored over", "could not be planted");
                    } else {
                        store_over(plain, p.sub, at);
                        say("a plain pointer isa stored over", sent(plain, "self", &cls_word));
                        say("...answering with",
                            cls_word == plain ? "the instance" : "something else");
                        const std::string again = sent(plain, "class", &cls_word);
                        say("...its -class", again != "answered"  ? again
                                             : cls_word == p.sub ? "the subclass"
                                                                 : "something else");
                    }
                }
            }
            return 0;
        }
