// Part of core/host/m32run.cpp: main's probe --allocators.
        if (do_allocators) {
            hdr("CoreFoundation's allocator constants");
            // What a guest reads out of each of the six, and what the bridges
            // make of the word when it is handed back. Every call below goes
            // through the trap a guest's own call goes through, so the answer
            // is dispatch's and not one bridge's.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0x50070000u;
            std::string perr;
            if (!memory.mapRange(scratch, 8192, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 8192);
            const uint32_t stack_top = scratch + 8192 - 128;
            auto call = [&](const char* sym, std::initializer_list<uint32_t> words) -> uint32_t {
                uint32_t trap = 0;
                for (const auto& imp : loader.imports())
                    if (imp.symbol == sym) trap = imp.trap_addr;
                if (!trap) trap = loader.trapForSymbol(sym);
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                if (idx == UINT32_MAX) {
                    printf("  no trap for %s\n", sym);
                    return 0xDEADBEEFu;
                }
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = stack_top;
                uint32_t i = 0, stack = 0;
                for (uint32_t v : words) {
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(stack_top + stack, v), stack += 4;
                    ++i;
                }
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  %s: \033[33m%s\033[0m\n", sym, br.error.c_str());
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };

            // ---- the words
            struct Named {
                const char* symbol;
                const void* host;
            };
            const Named constants[] = {
                {"_kCFAllocatorDefault", kCFAllocatorDefault},
                {"_kCFAllocatorSystemDefault", kCFAllocatorSystemDefault},
                {"_kCFAllocatorMalloc", kCFAllocatorMalloc},
                {"_kCFAllocatorMallocZone", kCFAllocatorMallocZone},
                {"_kCFAllocatorNull", kCFAllocatorNull},
                {"_kCFAllocatorUseContext", nullptr},
            };
            uint32_t null_word = 0, malloc_word = 0;
            for (const Named& c : constants) {
                uint32_t word = 0xDEADBEEFu;
                const bool answered = bridge.allocatorConstant(c.symbol, &word);
                char number[32];
                snprintf(number, sizeof number, "the number %#x", word);
                // A generated bridge turns a token back through tokenFor.
                const char* what = !answered                                            ? "not answered"
                                   : !word                                              ? "null"
                                   : c.host && bridge.tokenFor(word) == c.host          ? "a handle for the host's own"
                                   : bridge.isHandle(word)                              ? "A HANDLE FOR SOMETHING ELSE"
                                                                                        : number;
                printf("  %-38s  %s\n", c.symbol + 1, what);
                if (!strcmp(c.symbol, "_kCFAllocatorNull")) null_word = word;
                if (!strcmp(c.symbol, "_kCFAllocatorMalloc") && answered) malloc_word = word;
            }
            // And as the bind left them in this image: each import's sites
            // point at a cell, and the cell holds the word.
            {
                unsigned imported = 0, right = 0;
                std::string names;
                for (const auto& imp : loader.imports()) {
                    uint32_t word = 0;
                    if (imp.sites.empty() || !bridge.allocatorConstant(imp.symbol, &word)) continue;
                    ++imported;
                    names += std::string(names.empty() ? "" : " ") + (imp.symbol.c_str() + 13);
                    const uint32_t cell = memory.read<uint32_t>(imp.sites.front()) - imp.addend(0);
                    if (cell != imp.trap_addr && memory.isMapped(cell) && memory.read<uint32_t>(cell) == word) ++right;
                }
                printf("  %-38s  %u of %u%s%s\n", "this image's, bound to those words", right, imported,
                       names.empty() ? "" : ": ", names.c_str());
            }
            printf("  %-38s  %s\n", "the null allocator is told apart",
                   bridge.isNullAllocator(null_word) && !bridge.isNullAllocator(0) &&
                           !bridge.isNullAllocator(malloc_word)
                       ? "yes"
                       : "no");

            // ---- a deallocator
            //
            // Bytes the guest lends: a data over them holds them where they
            // lie, and its end frees nothing.
            const uint32_t bytes = scratch + 0x100;
            memcpy(memory.host(bytes), "lent to a data", 15);
            {
                const uint32_t data = call("_CFDataCreateWithBytesNoCopy", {0, bytes, 14, null_word});
                CFDataRef d = data && data != 0xDEADBEEFu ? (CFDataRef)bridge.objectFor(data) : nullptr;
                const bool in_place = d && CFDataGetBytePtr(d) == memory.host(bytes) && CFDataGetLength(d) == 14;
                if (d) CFRelease(d);
                printf("  %-38s  %s\n", "a data over lent bytes",
                       !d ? "NOT MADE"
                       : in_place && !memcmp(memory.host(bytes), "lent to a data", 15)
                           ? "holds them in place, and its end frees nothing"
                           : "A COPY");
            }
            // A block buffer is the one whose bridge asks: the guest's
            // memory is used where it lies only for kCFAllocatorNull, and
            // copied into a block of CoreMedia's for any other.
            const uint32_t block = scratch + 0x200, out = scratch + 0x400;
            memset(memory.host(block), 0x5A, 64);
            auto blockBuffer = [&](uint32_t structure, uint32_t block_allocator, int32_t* status) -> CMBlockBufferRef {
                memory.write<uint32_t>(out, 0xA5A5A5A5u);
                *status = static_cast<int32_t>(call("_CMBlockBufferCreateWithMemoryBlock",
                                                    {structure, block, 64, block_allocator, 0, 0, 64, 0, out}));
                const uint32_t h = memory.read<uint32_t>(out);
                return h && h != 0xA5A5A5A5u ? (CMBlockBufferRef)bridge.objectFor(h) : nullptr;
            };
            auto where = [&](CMBlockBufferRef bb) -> const char* {
                char* at = nullptr;
                if (!bb || CMBlockBufferGetDataPointer(bb, 0, nullptr, nullptr, &at) != noErr) return "NOT MADE";
                const bool same = !memcmp(at, memory.host(block), 64);
                return at == (char*)memory.host(block) ? "the guest's memory where it lies"
                       : same                       ? "a copy of it"
                                                    : "SOMETHING ELSE";
            };
            {
                int32_t st = 0;
                CMBlockBufferRef lent = blockBuffer(0, null_word, &st);
                printf("  %-38s  %s\n", "a block buffer, block allocator null", where(lent));
                if (lent) CFRelease(lent);
                CMBlockBufferRef copied = blockBuffer(0, 0, &st);
                printf("  %-38s  %s\n", "...and the default one", where(copied));
                if (copied) CFRelease(copied);
                printf("  %-38s  %s\n", "...and its block after both",
                       *memory.host(block) == 0x5A && *(memory.host(block) + 63) == 0x5A ? "intact" : "CHANGED");
            }

            // ---- an allocator
            //
            // The same constant in the first argument, where it is who makes
            // the object: nothing is made. Only where the guest can name it.
            if (null_word) {
                int32_t st = 0;
                CMBlockBufferRef none = blockBuffer(null_word, null_word, &st);
                printf("  %-38s  %d, %s\n", "a block buffer made with it", st,
                       none ? "AN OBJECT" : memory.read<uint32_t>(out) ? "THE SLOT LEFT" : "the slot null");
                // Hand-written, and a creation this host's CoreFoundation
                // does not answer as a device does.
                const uint32_t array = call("_CFArrayCreateMutable", {null_word, 0, 0});
                const uint32_t default_array = call("_CFArrayCreateMutable", {0, 0, 0});
                printf("  %-38s  %s, %s\n", "an array made with it",
                       array ? "AN OBJECT" : "nothing", default_array ? "one with the default" : "NONE WITH THE DEFAULT");
                const uint32_t no_copy = call("_CFDataCreateWithBytesNoCopy", {null_word, bytes, 14, null_word});
                printf("  %-38s  %s\n", "a data over lent bytes made with it", no_copy ? "AN OBJECT" : "nothing");
                const uint32_t allocated = call("_CFAllocatorAllocate", {null_word, 16, 0});
                const uint32_t default_memory = call("_CFAllocatorAllocate", {0, 16, 0});
                printf("  %-38s  %s, %s\n", "memory asked of it", allocated ? "A BLOCK" : "none",
                       default_memory ? "a block of the default" : "NONE OF THE DEFAULT");
                // Generated: one that answers the object, one that answers
                // through two slots, one that answers a status.
                const uint32_t date = call("_CFDateCreate", {null_word, 0, 0});
                printf("  %-38s  %s\n", "a generated creation with it", date ? "AN OBJECT" : "nothing");
                const uint32_t read_at = scratch + 0x410, write_at = scratch + 0x414;
                memory.write<uint32_t>(read_at, 0xA5A5A5A5u);
                memory.write<uint32_t>(write_at, 0xA5A5A5A5u);
                call("_CFStreamCreateBoundPair", {null_word, read_at, write_at, 64});
                printf("  %-38s  %s\n", "a generated pair with it",
                       memory.read<uint32_t>(read_at) || memory.read<uint32_t>(write_at) ? "A STREAM" : "both ends null");
                memory.write<uint32_t>(out, 0);
                const int32_t empty =
                    static_cast<int32_t>(call("_CMBlockBufferCreateEmpty", {null_word, 0, 0, out}));
                printf("  %-38s  %d, %s\n", "a generated status with it", empty,
                       memory.read<uint32_t>(out) ? "AN OBJECT" : "the slot null");
            }
            // ...and an allocator that does allocate is the one the host
            // makes the object with.
            if (malloc_word) {
                const uint32_t data = call("_CFDataCreate", {malloc_word, bytes, 14});
                CFDataRef d = data && data != 0xDEADBEEFu ? (CFDataRef)bridge.objectFor(data) : nullptr;
                printf("  %-38s  %s\n", "a generated creation with malloc's",
                       !d ? "NOT MADE" : CFGetAllocator(d) == kCFAllocatorMalloc ? "made with the host's" : "MADE WITH ANOTHER");
                if (d) CFRelease(d);
            }
            return 0;
        }
