// Part of core/host/m32run.cpp: main's probe --heapbits.
        if (do_heapbits) {
            hdr("a heap pointer's high bits");
            // A device's malloc never handed out a pointer with bit 30 or bit
            // 31 set, and code of the era did things to a pointer that only
            // work if neither is. The one this is written for clears bit 30
            // of every pointer its pool is handed back, and reads the block's
            // header from the word in front:
            //
            //   bic r1, r0, #0x40000000 ; ldr r0, [r1, #-4] ; bx lr
            //
            // assembled for ARM and for Thumb and run by the interpreter and
            // the JIT, on a pointer sixteen bytes into a 5 MB block with a
            // marker in the word in front of it. Then the two arenas: what
            // the first blocks' addresses are, where a block comes from once
            // the low arena is used up, and whether the heap's own answers --
            // malloc_size, free, a realloc that has to move, the fault
            // report's account of an address, the zeroing of a freed large
            // block, the books -- are the same above as below. With
            // IOS32_LOW_MALLOC=0 there is no low arena and the routine
            // faults, which is what every guest that does this did.
            static const uint32_t kArm[] = {0xe3c01101, 0xe5110004, 0xe12fff1e};
            static const uint16_t kThumb[] = {0xf020, 0x4180, 0xf851, 0x0c04, 0x4770, 0xbf00};
            constexpr uint32_t kMarker = 0x7ea5eed5u;
            const uint32_t scratch = 0xB6000000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x10000, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, 0x10000);
            const uint32_t arm_code = scratch, thumb_code = scratch + 0x400;
            memcpy(memory.host(arm_code), kArm, sizeof kArm);
            memcpy(memory.host(thumb_code), kThumb, sizeof kThumb);
            // The one way code outside an image is run at all; see
            // noteCodeCopiedOutOfAnImage.
            noteCodeCopiedOutOfAnImage(scratch, 0x800);
            const uint32_t stack_top = scratch + 0x10000 - 256;

            GuestHeap& heap = bridge.libc().heap();
            Interpreter probe(img, memory, loader);
            auto say = [](const char* what, const std::string& value) {
                printf("  %-52s  %s\n", what, value.c_str());
            };
            auto hex = [](uint32_t v) {
                char buf[16];
                snprintf(buf, sizeof buf, "%#x", v);
                return std::string(buf);
            };
            auto yes = [](bool v) { return std::string(v ? "yes" : "no"); };
            // The guest's own entry points, as a guest reaches them.
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = stack_top;
                uint32_t i = 0;
                for (uint32_t v : regs) probe.cpu().r[i++] = v;
                probe.cpu().lr() = 0;
                std::string serr;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    printf("  %-30s declined: %s\n", sym, serr.c_str());
                    return 0u;
                }
                return probe.cpu().r[0];
            };
            auto low_bits = [](uint32_t p) { return p && (p & 0xC0000000u) == 0; };
            auto where = [&](uint32_t p) {
                return std::string(!p                     ? "refused"
                                   : p >= kMallocHeapBase ? "the arena above"
                                   : p >= kLowMallocBase  ? "the low arena"
                                                          : "neither arena");
            };

            say("the low arena", lowMallocArena() ? "on" : "off");
            say("the two arenas hold, in megabytes", std::to_string(heap.capacity() >> 20));
            // What lies in front of an arena's first block: bytes that can be
            // read, and that the heap has never had.
            auto front = [&](uint32_t base) {
                const uint32_t first = base + GuestHeap::kInFront;
                return std::string(!memory.isMapped(base) || !memory.readable(base, first - base)
                                       ? "nothing"
                                   : !heap.describe(first - 4).empty() ? "a block"
                                   : heap.describe(first).empty()      ? "no block after it"
                                                                       : "bytes to read");
            };
            say("in front of the low arena's first block", front(kLowMallocBase));
            say("in front of the first block of the one above", front(kMallocHeapBase));

            // The first blocks a guest takes, by each way of asking. The one
            // that is grown is too large for a hole a page-aligned block
            // leaves in front of itself, so it is the last block of its arena
            // when it is asked to grow.
            const uint32_t small = call("_malloc", {48});
            const uint32_t last = call("_malloc", {8192});
            const uint32_t grown = call("_realloc", {last, 12000});
            const uint32_t pool = call("_malloc", {5u << 20});
            const uint32_t cleared = call("_calloc", {100, 64});
            say("malloc of 48 bytes: bits 30 and 31 clear", yes(low_bits(small)));
            say("malloc of 5 MB: bits 30 and 31 clear", yes(low_bits(pool)));
            say("calloc: bits 30 and 31 clear", yes(low_bits(cleared)));
            say("realloc: bits 30 and 31 clear", yes(low_bits(grown)));
            say("the last block of its arena grows where it is", yes(grown && grown == last));
            if (!small || !pool || !cleared || !grown) return 1;

            // The routine, on a pointer into the 5 MB block.
            const uint32_t user = pool + 16;
            memory.write<uint32_t>(user - 4, kMarker);
            const uint32_t masked = (user & ~0x40000000u) - 4;
            const bool readable = memory.isMapped(masked) && memory.readable(masked, 4);
            // The JIT's two lines are build/m32run-jit's (IOS32_JIT): the binary
            // without a JIT runs the routine by the interpreter alone.
            const int kEngines = IOS32_JIT ? 2 : 1;
            for (int engine = 0; engine < kEngines; ++engine) {
#if IOS32_JIT
                // Whatever IOS32_ENGINE gave the run, an engine here is the one it is
                // called: the interpreter is the interpreter, and a JIT is the one
                // made for the probe below.
                probe.setJit(0);
                std::unique_ptr<Jit> jit;
                if (engine == 1) {
                    jit.reset(new Jit(probe));
                    if (!jit->available()) {
                        printf("  jit unavailable: %s\n", jit->whyNot());
                        break;
                    }
                }
#endif
                for (int thumb = 0; thumb < 2; ++thumb) {
                    const uint32_t fn = thumb ? thumb_code : arm_code;
                    auto reset = [&] {
                        for (uint32_t& r : probe.cpu().r) r = 0;
                        probe.cpu().sp() = stack_top;
                    };
                    reset();
                    const std::string what =
                        std::string(engine ? "jit " : "interpreter ") + (thumb ? "thumb" : "arm") +
                        " bic #0x40000000 then ldr [r1, #-4]";
                    StopReason r;
                    if (engine == 1) {
                        // Compiled code is not run into a load that cannot be
                        // answered: the interpreter's arm above is the one
                        // that says what happens then.
                        if (!readable) {
                            say(what.c_str(), "not run, the word is not there to load");
                            continue;
                        }
                        // The same call as the interpreter's: with a JIT
                        // made for it, its slices run there.
                        r = probe.callPointer(fn | (thumb ? 1u : 0u), {user}, 1000);
                    } else {
                        r = probe.callPointer(fn | (thumb ? 1u : 0u), {user}, 1000);
                    }
                    if (r == StopReason::Returned) {
                        say(what.c_str(),
                            probe.cpu().r[0] == kMarker
                                ? "returns the marker"
                                : "returns " + hex(probe.cpu().r[0]) + ", not the marker");
                    } else {
                        say(what.c_str(),
                            std::string("is a ") + stopReasonName(r) + " at the pointer " +
                                (probe.faultAddr() == masked ? "with bit 30 cleared, less four"
                                                             : hex(probe.faultAddr())));
                    }
                }
            }

            // The low arena used up, in three sizes, so that what is left of
            // it is less than the smallest: each is taken until one comes
            // from the arena above. Nothing here is written to, so the
            // megabytes are address space and not memory.
            unsigned below = 0;
            auto fill = [&](uint32_t size) {
                for (unsigned i = 0; i < 8192; ++i) {
                    const uint32_t p = heap.alloc(size);
                    if (!p || p >= kMallocHeapBase) return p;
                    ++below;
                }
                return 0u;
            };
            const uint32_t above16 = fill(16u << 20);
            say("16 MB blocks from the low arena before one is not", std::to_string(below));
            say("...and that one is from", where(above16));
            const uint32_t above1 = fill(1u << 20);
            const uint32_t above64k = fill(64u << 10);
            say("...as a 1 MB and a 64 KB block are in their turn",
                where(above1) + ", " + where(above64k));
            if (!above16 || !above1 || !above64k) return 1;
            // What is left below is still used: a small block fits in it.
            const uint32_t tail = call("_malloc", {256});
            say("a 256-byte block after those is from", where(tail));

            // The heap's own answers about a block above.
            say("malloc_size of the 1 MB block above",
                std::to_string(call("_malloc_size", {above1})));
            auto placed = [&](uint32_t at) {
                const std::string d = heap.describe(at);
                const size_t of = d.find(" of ");
                return d.empty() ? std::string("nothing")
                                 : d.substr(1, of == std::string::npos ? of : of - 1);
            };
            say("the fault report's word for a block below", placed(pool + 100));
            say("...for one above", placed(above1 + 100));
            call("_free", {above1});
            say("malloc_size of the block above once it is freed",
                std::to_string(call("_malloc_size", {above1})));
            say("...and the report's word for it then", placed(above1 + 100));

            // A block that outgrows what its arena has left moves, with what
            // it held, and the block it was is given back.
            if (tail) {
                for (uint32_t i = 0; i < 256; i += 4)
                    memory.write<uint32_t>(tail + i, 0xC0FFEE00u + i);
                const uint32_t moved = call("_realloc", {tail, 1u << 20});
                bool same = moved != 0;
                for (uint32_t i = 0; same && i < 256; i += 4)
                    same = memory.read<uint32_t>(moved + i) == 0xC0FFEE00u + i;
                say("that block grown to 1 MB is in",
                    where(moved) + (same ? ", with its bytes" : ", WITHOUT ITS BYTES"));
                say("...and malloc_size of where it was",
                    std::to_string(call("_malloc_size", {tail})));
            }

            // A block reallocated to no bytes: Darwin answers a new block
            // of the smallest size and frees the old one, and a guest reads
            // NULL as the allocation having failed.
            {
                const uint32_t was = call("_malloc", {32});
                memory.write<uint32_t>(was, 0x5EED5EEDu);
                const uint32_t now = call("_realloc", {was, 0});
                say("a block reallocated to no bytes is",
                    !now ? "NULL"
                         : now == was ? "the block itself"
                                      : "a new block of " +
                                            std::to_string(call("_malloc_size", {now})) + " bytes");
                say("...and malloc_size of the block it was",
                    std::to_string(call("_malloc_size", {was})));
                const uint32_t zoned = call("_malloc_zone_realloc", {0, call("_malloc", {32}), 0});
                say("...and through a zone", zoned ? "a new block" : "NULL");
                say("...and nothing reallocated to no bytes",
                    call("_realloc", {0, 0}) ? "a new block" : "NULL");
                if (now) call("_free", {now});
                if (zoned) call("_free", {zoned});
            }

            // A large block's bytes do not outlive it above either; see
            // --heapleftovers for the rule. With no hold-back the free is
            // where the block reaches the free list.
            {
                setQuarantineBudget(0);
                const uint32_t big = heap.alloc(64u << 10);
                const uint32_t fence = heap.alloc(64u << 10);
                bool zero = big && fence && big >= kMallocHeapBase;
                if (zero) {
                    memset(memory.host(big), 0xA5, 64u << 10);
                    heap.free(big);
                    const uint8_t* b = static_cast<const uint8_t*>(memory.host(big));
                    for (uint32_t i = 0; zero && i < (64u << 10); ++i) zero = b[i] == 0;
                }
                say("a 64 KB block above is from", where(big));
                say("...and is zero once it is freed and let go", yes(zero));
            }

            {
                const std::string books = heap.selfCheck();
                const size_t at = books.rfind("; ");
                say("the books", at == std::string::npos ? books : books.substr(at + 2));
            }

            // And a block above still has the bit, so the routine on a
            // pointer into one faults on nothing -- as a callback's, which is
            // where the report that places the address is made. Last, and
            // once: nothing of the guest's runs after it.
            bridge.setDeathHandler([](ObjCBridge::Death, const char*) {});
            {
                // A callback is refused until the session has a guest
                // running, which is its first trap that takes the bridge:
                // time(NULL), for want of any other.
                const uint32_t trap = loader.trapForSymbol("_time");
                const uint32_t idx = trap ? loader.importIndexForTrap(trap) : UINT32_MAX;
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().sp() = stack_top;
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  this app has no time() to start the session with\n");
                    return 0;
                }
            }
            const uint32_t user_above = above16 + 16;
            memory.write<uint32_t>(user_above - 4, kMarker);
            uint64_t res = 0;
            std::string why;
            const bool ran = bridge.callGuestPointer(arm_code, {user_above}, {}, &res, &why);
            const size_t at = why.find(", the address it touched");
            // The clause about the address and no more: the heap's own
            // account comes after it, and then who called whom.
            const size_t end = at == std::string::npos ? at : why.find(", heap:", at);
            say("the routine on a pointer into a block above",
                ran ? "returns " + hex(static_cast<uint32_t>(res))
                    : std::string("faults"));
            if (!ran) {
                printf("  the report says: %s\n",
                       at == std::string::npos
                           ? ("NOTHING OF THE ADDRESS, ONLY " + why).c_str()
                           : why.substr(at + 2, end == std::string::npos ? end : end - at - 2)
                                 .c_str());
            }
            return 0;
        }
