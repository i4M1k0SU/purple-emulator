// Part of core/host/m32run.cpp: main's probe --heap-holes.
        if (do_heapholes) {
            hdr("a heap with many holes");
            // Where best fit puts a block, and what it costs to find out. The
            // guest heap reads its holes in size order now, and the claim is
            // that this changes nothing but the time: every block lands
            // where reading every hole in address order put it -- the
            // smallest hole that holds it once it starts on its boundary
            // (sixteen bytes for a tiny block, 512 for a small one, a page
            // for a large one), the lowest of those, the front of its hole
            // left free, what is over left as a hole of its own -- but for
            // the one bound the size order sets: a hole too short for the
            // block's start is looked past thirty-two times, and then the
            // smallest hole that holds the block wherever it starts is taken.
            //
            // So that reading is written out again here, as plainly as it
            // can be, over a list of its own: one arena, holes in a vector
            // sorted by address, every hole compared for every request. A
            // heap of this probe's own and the model are given the same
            // requests and have to answer with the same addresses -- first
            // a run of mixed sizes, frees and reallocs, small and large;
            // then the case that cost a guest an eighth of its first frame,
            // twenty thousand blocks into twenty thousand holes none of
            // which fits exactly, against the clock.
            struct Model {
                uint32_t base = 0, next = 0, size = 0;
                std::vector<std::pair<uint32_t, uint32_t>> holes;  // (addr, size)
                std::unordered_map<uint32_t, uint32_t> live;       // block -> size
                static uint32_t need(uint32_t asked) {
                    return GuestHeap::quantum(asked ? asked : 1);
                }
                static uint32_t lead(uint32_t align, uint32_t at) {
                    return (0u - at) & (align - 1);
                }
                static int kind(uint32_t bytes) {
                    return bytes <= GuestHeap::kTinyLimit ? 0 : bytes < GuestHeap::kLargeAlloc ? 1 : 2;
                }
                void release(uint32_t block, uint32_t bytes) {
                    const size_t i =
                        std::lower_bound(holes.begin(), holes.end(),
                                         std::pair<uint32_t, uint32_t>{block, 0u}) -
                        holes.begin();
                    holes.insert(holes.begin() + i, {block, bytes});
                    if (i + 1 < holes.size() &&
                        holes[i].first + holes[i].second == holes[i + 1].first) {
                        holes[i].second += holes[i + 1].second;
                        holes.erase(holes.begin() + i + 1);
                    }
                    if (i > 0 && holes[i - 1].first + holes[i - 1].second == holes[i].first) {
                        holes[i - 1].second += holes[i].second;
                        holes.erase(holes.begin() + i);
                    }
                }
                uint32_t alloc(uint32_t asked) {
                    if (asked == 0) asked = 1;
                    return place(need(asked), GuestHeap::alignmentFor(asked));
                }
                uint32_t place(uint32_t want, uint32_t align) {
                    // Holes compared by length, then address.
                    auto before = [&](size_t x, size_t y) {
                        return holes[x].second != holes[y].second ? holes[x].second < holes[y].second
                                                                  : holes[x].first < holes[y].first;
                    };
                    const uint64_t sure = static_cast<uint64_t>(want) + align - 16;
                    size_t best = holes.size(), longest = holes.size();
                    for (size_t i = 0; i < holes.size(); ++i) {
                        if (holes[i].second < want + lead(align, holes[i].first)) continue;
                        if (best == holes.size() || before(i, best)) best = i;
                        if (holes[i].second >= sure && (longest == holes.size() || before(i, longest)))
                            longest = i;
                    }
                    // The holes too short for their start that come before
                    // the best one: thirty-two of them, and the size order
                    // has taken the smallest hole long enough for any start.
                    if (best < holes.size() && align > 16) {
                        unsigned short_ones = 0;
                        for (size_t i = 0; i < holes.size(); ++i) {
                            if (holes[i].second < want ||
                                holes[i].second >= want + lead(align, holes[i].first))
                                continue;
                            short_ones += before(i, best) ? 1 : 0;
                        }
                        if (short_ones >= 32) best = longest;
                    }
                    if (best < holes.size()) {
                        size_t i = best;
                        const uint32_t l = lead(align, holes[i].first);
                        const uint32_t block = holes[i].first + l;
                        const uint32_t have = holes[i].second - l;
                        if (l) {
                            holes[i].second = l;
                            holes.insert(holes.begin() + i + 1, {block, have});
                            ++i;
                        }
                        if (have - want) holes[i] = {block + want, have - want};
                        else holes.erase(holes.begin() + i);
                        live[block] = want;
                        return block;
                    }
                    const uint32_t l = lead(align, next);
                    if (static_cast<uint64_t>(next) + l + want >
                        static_cast<uint64_t>(base) + size) return 0;
                    if (l) {
                        const uint32_t front = next;
                        next += l;
                        release(front, l);
                    }
                    const uint32_t block = next;
                    next += want;
                    live[block] = want;
                    return block;
                }
                void free(uint32_t addr) {
                    auto it = live.find(addr);
                    if (it == live.end()) return;
                    const uint32_t bytes = it->second;
                    live.erase(it);
                    release(addr, bytes);
                }
                // As the device's realloc chose: kept, cut down or grown
                // where it is within its class, moved when cut to half or
                // less into another, and grown in place into any.
                uint32_t realloc(uint32_t addr, uint32_t asked) {
                    const uint32_t old = live[addr];
                    const uint32_t want = need(asked);
                    if (want == old) return addr;
                    if (want < old) {
                        if (want > old / 2) return addr;
                        if (kind(want) == kind(old)) {
                            live[addr] = want;
                            release(addr + want, old - want);
                            return addr;
                        }
                        const uint32_t fresh = alloc(asked);
                        if (!fresh) return 0;
                        free(addr);
                        return fresh;
                    }
                    if (addr + old == next &&
                        static_cast<uint64_t>(addr) + want <=
                            static_cast<uint64_t>(base) + size) {
                        next = addr + want;
                        live[addr] = want;
                        return addr;
                    }
                    for (size_t i = 0; i < holes.size(); ++i) {
                        if (holes[i].first != addr + old) continue;
                        if (old + holes[i].second < want) break;
                        const uint32_t rest = old + holes[i].second - want;
                        if (rest) holes[i] = {addr + want, rest};
                        else holes.erase(holes.begin() + i);
                        live[addr] = want;
                        return addr;
                    }
                    const uint32_t fresh = alloc(asked);
                    if (!fresh) return 0;
                    free(addr);
                    return fresh;
                }
            };

            const uint32_t arena = 0xC4000000u, arena_size = 0x04000000u;
            std::string perr;
            if (!memory.mapRange(arena, arena_size, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            // No hold-back: a freed block is a hole at once, in both.
            ios32::setQuarantineBudget(0);
            auto ms = [](std::chrono::steady_clock::time_point from) {
                return std::chrono::duration<double, std::milli>(
                           std::chrono::steady_clock::now() - from).count();
            };
            auto tally = [](const char* what, size_t same, size_t of) {
                printf("  %-58s  %zu of %zu\n", what, same, of);
            };
            {
                GuestHeap own;
                own.init(&memory, arena, arena_size);
                Model model;
                model.base = model.next = arena;
                model.size = arena_size;
                uint64_t seed = 0x9E3779B97F4A7C15ull;
                auto rnd = [&]() -> uint32_t {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    return static_cast<uint32_t>(seed >> 16);
                };
                auto a_size = [&]() -> uint32_t {
                    const uint32_t kind = rnd() % 100;
                    if (kind < 70) return 1 + rnd() % 496;
                    if (kind < 96) return 497 + rnd() % 14800;
                    return GuestHeap::kLargeAlloc + rnd() % 120000;
                };
                std::vector<uint32_t> held;
                size_t asked = 0, same = 0, larges = 0, grown = 0;
                for (uint32_t op = 0; op < 60000; ++op) {
                    const uint32_t what = rnd() % 100;
                    if (held.empty() || (what < 50 && held.size() < 4000)) {
                        const uint32_t n = a_size();
                        const uint32_t got = own.alloc(n), want = model.alloc(n);
                        ++asked;
                        same += got == want ? 1 : 0;
                        larges += n >= GuestHeap::kLargeAlloc ? 1 : 0;
                        if (got && got == want) held.push_back(got);
                        continue;
                    }
                    const size_t at = rnd() % held.size();
                    const uint32_t p = held[at];
                    if (what < 88) {
                        own.free(p);
                        model.free(p);
                        held[at] = held.back();
                        held.pop_back();
                        continue;
                    }
                    const uint32_t n = a_size();
                    const uint32_t got = own.realloc(p, n), want = model.realloc(p, n);
                    ++asked;
                    same += got == want ? 1 : 0;
                    grown += got == p && got == want ? 1 : 0;
                    if (got && got == want) {
                        held[at] = got;
                    } else {
                        held[at] = held.back();
                        held.pop_back();
                    }
                }
                tally("mixed sizes: placed where reading every hole places them", same, asked);
                printf("  %-58s  %zu large, %zu grown in place\n", "...of which", larges,
                       grown);
                printf("  %-58s  %zu and %zu\n", "...holes left, here and in the model",
                       own.freeBlocks(), model.holes.size());
                printf("  %-58s  %s\n", "...and the heap's own check",
                       own.selfCheck().c_str());
            }
            {
                // Every other one of forty thousand 64-byte blocks given
                // back: twenty thousand holes of 64 bytes with a live block
                // between each two. Then twenty thousand requests of 48: no
                // hole fits exactly, each lands in the lowest hole there is
                // and leaves sixteen bytes of it on the list.
                constexpr uint32_t kBlocks = 40000;
                GuestHeap own;
                own.init(&memory, arena, arena_size);
                Model model;
                model.base = model.next = arena;
                model.size = arena_size;
                std::vector<uint32_t> first;
                first.reserve(kBlocks);
                for (uint32_t i = 0; i < kBlocks; ++i) {
                    const uint32_t p = own.alloc(64);
                    model.alloc(64);
                    first.push_back(p);
                }
                for (uint32_t i = 0; i < kBlocks; i += 2) {
                    own.free(first[i]);
                    model.free(first[i]);
                }
                printf("  %-58s  %zu and %zu\n", "holes made, here and in the model",
                       own.freeBlocks(), model.holes.size());
                std::vector<uint32_t> got(kBlocks / 2), want(kBlocks / 2);
                const auto heap_from = std::chrono::steady_clock::now();
                for (uint32_t& p : got) p = own.alloc(48);
                const double heap_ms = ms(heap_from);
                const auto model_from = std::chrono::steady_clock::now();
                for (uint32_t& p : want) p = model.alloc(48);
                const double model_ms = ms(model_from);
                size_t same = 0;
                for (size_t i = 0; i < got.size(); ++i) same += got[i] && got[i] == want[i];
                tally("20000 blocks into 20000 holes: placed the same", same,
                      got.size());
                printf("  %-58s  %.1f ms\n", "...taken by the heap in", heap_ms);
                printf("  %-58s  %.1f ms\n", "...and by reading every hole, in the model",
                       model_ms);
                printf("  %-58s  %s\n", "...and the heap's own check",
                       own.selfCheck().c_str());
            }
            {
                // What a read that runs off the last block comes to, and that
                // none of it is handed out: see GuestHeap::usedAhead.
                const uint32_t fresh = arena + arena_size, room = 16u << 20;
                if (!memory.mapRange(fresh, room, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                GuestHeap own;
                own.init(&memory, fresh, room);
                auto bytes = [&](uint32_t at) {
                    return static_cast<const uint8_t*>(memory.host(at));
                };
                // How many byte values are come to in the two megabytes from
                // `at` on, and whether none is in the first 64 KB.
                auto ahead = [&](uint32_t at) {
                    std::set<uint8_t> met;
                    bool early = false;
                    const uint32_t many = std::min(fresh + room - at, 2u << 20);
                    for (uint32_t i = 0; i < many; ++i) {
                        met.insert(bytes(at)[i]);
                        early |= i < (64u << 10) && bytes(at)[i];
                    }
                    return std::to_string(met.size()) + (early ? ", some at once" : ", none at once");
                };
                auto dirty = [&](uint32_t at, uint32_t size) {
                    return std::count_if(bytes(at), bytes(at) + size, [](uint8_t b) { return b != 0; });
                };
                const uint32_t text = own.alloc(3404);
                printf("  %-58s  %s\n", "byte values past the last block",
                       ahead(text + 3584).c_str());
                size_t handed = 0;
                uint32_t last = 0;
                for (int i = 0; i < 30; ++i) {
                    last = own.alloc(200000);
                    handed += dirty(last, 200000);
                }
                printf("  %-58s  %zu\n", "...of them in six megabytes handed out after it", handed);
                const uint32_t grown = own.realloc(last, 3000000);
                printf("  %-58s  %s, %zu\n", "...or in the last block grown over them",
                       grown == last ? "in place" : "moved",
                       static_cast<size_t>(dirty(grown, 3000000)));
                printf("  %-58s  %s\n", "...and past that one",
                       ahead(grown + GuestHeap::quantum(3000000)).c_str());
                // To the last byte of the arena, and not one past it.
                while (own.alloc(200000)) {}
                while (own.alloc(4096)) {}
                printf("  %-58s  %zu\n", "...with the arena used up, left behind",
                       static_cast<size_t>(dirty(fresh, room)));
            }
            return 0;
        }
