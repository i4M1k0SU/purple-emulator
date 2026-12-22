// Part of core/host/m32run.cpp: main's probe --sorts and benchmark --bench-sorts: the sorts the bridge answers, with a guest comparator.
        // --sorts VIA:CMP2:CMP3:NEST:PLAIN -- qsort, qsort_r, qsort_b,
        // heapsort(_b), mergesort(_b) and bsearch, each reached the way a guest
        // reaches it: VIA is a guest function that calls the trap the state
        // block names with r0-r3 and a fifth argument, so every sort runs
        // inside a call into the guest and every comparison is a call nested
        // in it -- as in an app, where a sort is made from guest code. CMP2 is
        // a comparator of (a, b) and CMP3 one of (first, a, b), which writes
        // its first argument down and goes on as CMP2; both count their calls,
        // write their arguments down and compare the first words of the two
        // elements as signed ints. NEST sorts an array of three of its own
        // through qsort with PLAIN before it compares. The state block, at
        // 0xC1200000, is what the functions read: [0] calls, [4] how many
        // argument pairs to write down, [8] where, [12] the call to stop on
        // with an undefined instruction (0: none), [16] the first argument
        // CMP3 was last handed, [20] what VIA calls, [24] its fifth argument,
        // [28] its answer, [32] what NEST sorts with, [0x100] NEST's array.
        //
        // --bench-sorts VIA:CMP2 prices them: qsort and heapsort of n = 16,
        // 100 and 1000 elements, sorted and random, through the same doors,
        // in ns per sort and per comparison, the least of five rounds.
        if (!sorts_spec.empty() || !bench_sorts_spec.empty()) {
            hdr(sorts_spec.empty() ? "bench: the sorts that call back" : "the sorts that call back");
            const std::string& spec = sorts_spec.empty() ? bench_sorts_spec : sorts_spec;
            std::vector<uint32_t> fns;
            for (const char* at = spec.c_str(); *at;) {
                char* end = nullptr;
                fns.push_back(static_cast<uint32_t>(strtoul(at, &end, 0)));
                at = *end == ':' ? end + 1 : end;
                if (end == at && *at) break;
            }
            const size_t want = sorts_spec.empty() ? 2 : 5;
            if (fns.size() < want) {
                fprintf(stderr, "error: --sorts wants VIA:CMP2:CMP3:NEST:PLAIN, --bench-sorts VIA:CMP2\n");
                return 1;
            }
            const uint32_t via = fns[0], cmp2 = fns[1];
            const uint32_t cmp3 = fns.size() > 2 ? fns[2] : 0, nest = fns.size() > 3 ? fns[3] : 0,
                           plain = fns.size() > 4 ? fns[4] : 0;
            const uint32_t state = 0xC1200000u, span = 0x100000u;
            {
                std::string perr;
                if (!memory.mapRange(state, span, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                memset(memory.host(state), 0, span);
            }
            // callGuest refuses until the session has run guest code, which it
            // learns at the first trap through the bridge's locked door.
            {
                Interpreter warm(img, memory, loader);
                warm.cpu().lr() = 0;
                bridge.dispatch(warm, loader.importIndexForTrap(loader.trapForSymbol("_getpid")));
            }
            const uint32_t log_at = state + 0x10000, log_cap = 0x8000;  // pairs
            const uint32_t array = state + 0x60000, key_cell = state + 0x200, block = state + 0x240;
            const uint32_t inner = state + 0x100;
            // A block literal whose invoke is CMP3: qsort_b's and the others'
            // comparator is entered with the literal first.
            memory.write<uint32_t>(block + 12, cmp3);
            memory.write<uint32_t>(state + 32, loader.trapForSymbol("_qsort"));
            auto calls = [&] { return memory.read<uint32_t>(state); };
            // One call of `sym` from guest code, through VIA: r0-r3, and the
            // fifth argument where a fifth is passed.
            auto through = [&](const char* sym, uint32_t r0, uint32_t r1, uint32_t r2, uint32_t r3,
                               uint32_t fifth, std::string* why) {
                memory.write<uint32_t>(state + 20, loader.trapForSymbol(sym));
                memory.write<uint32_t>(state + 24, fifth);
                memory.write<uint32_t>(state + 28, 0xDEADBEEFu);
                uint64_t result = 0;
                why->clear();
                return bridge.callGuest(via, {r0, r1, r2, r3}, {}, &result, why);
            };
            struct Kind {
                const char* sym;
                bool stable, unstable_args;
                int first;  // 0: (a, b); 1: qsort_r's thunk first; 2: a block's literal first
            };
            const Kind kinds[] = {
                {"_qsort", false, true, 0},      {"_qsort_r", false, true, 1},
                {"_qsort_b", false, true, 2},    {"_heapsort", false, true, 0},
                {"_heapsort_b", false, true, 2}, {"_mergesort", true, false, 0},
                {"_mergesort_b", true, false, 2},
            };
            // One sort of `n` elements of `width` bytes through `k`: the first
            // word of each is its key and the second, where there is one, its
            // place before the sort. Answers the comparator's count, or -1.
            auto sortOnce = [&](const Kind& k, uint32_t n, uint32_t width, std::string* why) -> long {
                memory.write<uint32_t>(state, 0);
                memory.write<uint32_t>(state + 16, 0);
                const uint32_t thunk = 0x7A11u;
                bool ok;
                if (k.first == 1) ok = through(k.sym, array, n, width, thunk, cmp3, why);
                else if (k.first == 2) ok = through(k.sym, array, n, width, block, 0, why);
                else ok = through(k.sym, array, n, width, cmp2, 0, why);
                if (!ok) return -1;
                if (k.first == 1 && calls() && memory.read<uint32_t>(state + 16) != thunk) return -2;
                if (k.first == 2 && calls() && memory.read<uint32_t>(state + 16) != block) return -2;
                return calls();
            };
            const char* const inputs[] = {"sorted", "reversed", "random", "equal", "few", "organ"};
            uint32_t seed = 12345;
            auto next = [&] {
                seed = seed * 1103515245u + 12345u;
                return seed >> 8;
            };
            auto fill = [&](int input, uint32_t n, uint32_t width) {
                seed = 12345 + n;
                for (uint32_t i = 0; i < n; ++i) {
                    int32_t key = 0;
                    switch (input) {
                        case 0: key = static_cast<int32_t>(i); break;
                        case 1: key = static_cast<int32_t>(n - 1 - i); break;
                        case 2: key = static_cast<int32_t>(next() % (4 * n + 1)) - static_cast<int32_t>(n); break;
                        case 3: key = 7; break;
                        case 4: key = static_cast<int32_t>(next() % 4); break;
                        default: key = static_cast<int32_t>(std::min(i, n - 1 - i)); break;
                    }
                    const uint32_t at = array + i * width;
                    memory.write<int32_t>(at, key);
                    if (width >= 8) memory.write<uint32_t>(at + 4, i);
                    if (width >= 12) memory.write<uint32_t>(at + 8, ~i);
                }
            };

            if (!sorts_spec.empty()) {
                memory.write<uint32_t>(state + 4, log_cap);
                memory.write<uint32_t>(state + 8, log_at);
                const uint32_t sizes[] = {0, 1, 2, 6, 7, 8, 40, 41, 1000};
                const uint32_t widths[] = {4, 8, 12};
                // The comparisons of 1000 elements of eight bytes, by input:
                // [kind][input].
                long counts[7][6] = {};
                for (size_t ki = 0; ki < sizeof kinds / sizeof kinds[0]; ++ki) {
                    const Kind& k = kinds[ki];
                    unsigned ran = 0, in_order = 0, permutation = 0, args_in = 0, first_ok = 0, stable = 0;
                    std::string failed;
                    for (int input = 0; input < 6; ++input) {
                        for (uint32_t n : sizes) {
                            for (uint32_t width : widths) {
                                fill(input, n, width);
                                std::vector<int32_t> keys_before;
                                for (uint32_t i = 0; i < n; ++i) keys_before.push_back(memory.read<int32_t>(array + i * width));
                                std::string why;
                                const long made = sortOnce(k, n, width, &why);
                                ++ran;
                                if (made < 0) {
                                    if (failed.empty())
                                        failed = std::string(inputs[input]) + " " + std::to_string(n) + "x" +
                                                 std::to_string(width) + ": " +
                                                 (made == -2 ? "the first argument was not its own" : why);
                                    continue;
                                }
                                first_ok += 1;
                                if (n == 1000 && width == 8) counts[ki][input] = made;
                                bool sorted = true, perm = true, keeps = true, inside = true;
                                std::vector<int32_t> keys_after;
                                std::vector<bool> seen(n, false);
                                for (uint32_t i = 0; i < n; ++i) {
                                    const uint32_t at = array + i * width;
                                    keys_after.push_back(memory.read<int32_t>(at));
                                    if (i && keys_after[i - 1] > keys_after[i]) sorted = false;
                                    if (width >= 8) {
                                        const uint32_t was = memory.read<uint32_t>(at + 4);
                                        if (was >= n || seen[was])
                                            perm = false;
                                        else
                                            seen[was] = true;
                                        if (width >= 12 && memory.read<uint32_t>(at + 8) != ~was) perm = false;
                                        if (i && keys_after[i - 1] == keys_after[i] &&
                                            memory.read<uint32_t>(at - width + 4) > was)
                                            keeps = false;
                                    }
                                }
                                std::sort(keys_before.begin(), keys_before.end());
                                if (keys_before != keys_after) perm = false;
                                const uint32_t logged = std::min<uint32_t>(static_cast<uint32_t>(made), log_cap);
                                for (uint32_t p = 0; p < 2 * logged; ++p) {
                                    const uint32_t a = memory.read<uint32_t>(log_at + 4 * p);
                                    if (a < array || a >= array + n * width || (a - array) % width) inside = false;
                                }
                                in_order += sorted;
                                permutation += perm;
                                args_in += inside;
                                stable += keeps;
                            }
                        }
                    }
                    printf("  %-13s %u sorts: answered %u, in order %u, a permutation %u, every argument an "
                           "element %u, equal keys in their order %u%s%s\n",
                           k.sym + 1, ran, first_ok, in_order, permutation, args_in, stable,
                           failed.empty() ? "" : "; first failure: ", failed.c_str());
                }
                printf("  comparisons for 1000 elements:");
                for (const char* input : inputs) printf(" %s", input);
                printf("\n");
                for (size_t ki = 0; ki < sizeof kinds / sizeof kinds[0]; ++ki) {
                    printf("    %-13s", kinds[ki].sym + 1);
                    for (int input = 0; input < 6; ++input) printf(" %ld", counts[ki][input]);
                    printf("\n");
                }

                // And the guards, against the input built to defeat a
                // quicksort: McIlroy's adversary ("A Killer Adversary for
                // Quicksort", 1999), a comparator that settles each
                // element's value only when it has to and makes every pivot a
                // bad one. Host-side, over the sort itself (ios32/guest_sort.h):
                // with the depth bound and with none, and the same with an
                // insertion pass that never gives up -- what libc has.
                {
                    const uint32_t n = 1000;
                    auto adversary = [&](uint32_t depth) {
                        std::vector<uint32_t> items(n), val(n, n);
                        for (uint32_t i = 0; i < n; ++i) items[i] = i;
                        uint32_t solid = 0, candidate = 0;
                        long compared = 0;
                        bool stop = false;
                        auto c = [&](uint32_t i, uint32_t j) -> int {
                            ++compared;
                            const uint32_t x = items[i], y = items[j];
                            if (val[x] == n && val[y] == n) val[x == candidate ? x : y] = solid++;
                            if (val[x] == n) candidate = x;
                            else if (val[y] == n) candidate = y;
                            return val[x] < val[y] ? -1 : val[x] > val[y];
                        };
                        auto s = [&](uint32_t i, uint32_t j) { std::swap(items[i], items[j]); };
                        quicksortGuestRange(0, n, depth, c, s, stop);
                        bool sorted = true;
                        for (uint32_t i = 1; i < n; ++i)
                            if (val[items[i - 1]] > val[items[i]]) sorted = false;
                        return sorted ? compared : -compared;
                    };
                    printf("  an adversary's 1000 elements: %ld comparisons; with no depth bound, %ld\n",
                           adversary(guestSortDepthBound(n)), adversary(UINT32_MAX));
                }

                // bsearch over 1000 sorted keys, each one asked for and one
                // that is not there: found where it lies, in at most ten.
                {
                    memory.write<uint32_t>(state + 4, 0);
                    fill(0, 1000, 8);
                    unsigned found = 0;
                    uint32_t most = 0;
                    std::string why;
                    for (uint32_t i = 0; i < 1000; ++i) {
                        memory.write<int32_t>(key_cell, static_cast<int32_t>(i));
                        memory.write<uint32_t>(state, 0);
                        if (!through("_bsearch", key_cell, array, 1000, 8, cmp2, &why)) break;
                        if (memory.read<uint32_t>(state + 28) == array + i * 8) ++found;
                        most = std::max(most, calls());
                    }
                    memory.write<int32_t>(key_cell, 5000);
                    through("_bsearch", key_cell, array, 1000, 8, cmp2, &why);
                    printf("  bsearch of 1000: found %u of 1000 where they lie, at most %u comparisons; "
                           "one not there answers %u%s%s\n",
                           found, most, memory.read<uint32_t>(state + 28), why.empty() ? "" : ": ", why.c_str());
                }

                // A comparator that calls the bridge itself: it sorts an array
                // of three of its own through qsort, a sort nested in a sort.
                {
                    memory.write<uint32_t>(state + 4, 0);
                    fill(2, 100, 8);
                    memory.write<int32_t>(inner, 3);
                    memory.write<int32_t>(inner + 4, 1);
                    memory.write<int32_t>(inner + 8, 2);
                    memory.write<uint32_t>(state, 0);
                    std::string why;
                    const bool ok = through("_qsort", array, 100, 8, nest, 0, &why);
                    bool sorted = true;
                    for (uint32_t i = 1; i < 100; ++i)
                        if (memory.read<int32_t>(array + 8 * (i - 1)) > memory.read<int32_t>(array + 8 * i)) sorted = false;
                    const bool inner_sorted = memory.read<int32_t>(inner) == 1 &&
                                              memory.read<int32_t>(inner + 4) == 2 &&
                                              memory.read<int32_t>(inner + 8) == 3;
                    printf("  a comparator that sorts inside itself: answered %d, in order %d, its own array in "
                           "order %d, %u comparisons%s%s\n",
                           ok, sorted, inner_sorted, calls(), why.empty() ? "" : ": ", why.c_str());
                }

                // A comparator that stops -- an undefined instruction -- on its
                // fifth call: the sort stops there, and says why. Then the next
                // sort runs as before.
                for (const char* sym : {"_qsort", "_heapsort", "_mergesort", "_bsearch"}) {
                    fill(2, 1000, 8);
                    memory.write<uint32_t>(state, 0);
                    memory.write<uint32_t>(state + 12, 5);
                    std::string why;
                    const bool ok = !strcmp(sym, "_bsearch")
                                        ? through(sym, key_cell, array, 1000, 8, cmp2, &why)
                                        : through(sym, array, 1000, 8, cmp2, 0, &why);
                    memory.write<uint32_t>(state + 12, 0);
                    const size_t cut = why.find(" at ");
                    printf("  %s with a comparator that stops on its fifth call: answered %d after %u "
                           "comparisons: %s\n",
                           sym + 1, ok, calls(), why.substr(0, cut).c_str());
                }
                {
                    fill(2, 1000, 8);
                    std::string why;
                    const long made = sortOnce(kinds[0], 1000, 8, &why);
                    bool sorted = made > 0;
                    for (uint32_t i = 1; i < 1000; ++i)
                        if (memory.read<int32_t>(array + 8 * (i - 1)) > memory.read<int32_t>(array + 8 * i)) sorted = false;
                    printf("  ...and the next sort runs: in order %d%s%s\n", sorted, why.empty() ? "" : ": ",
                           why.c_str());
                }
                return 0;
            }

            // The benchmark. No argument is written down.
            memory.write<uint32_t>(state + 4, 0);
            for (const char* sym : {"_qsort", "_heapsort"}) {
                for (uint32_t n : {16u, 100u, 1000u}) {
                    for (int input : {0, 2}) {
                        const uint32_t reps = std::max(1u, 20000u / n);
                        double best = 1e300;
                        uint64_t compared = 0;
                        std::string why;
                        bool ok = true;
                        for (int round = 0; round < 5 && ok; ++round) {
                            double spent = 0;
                            compared = 0;
                            for (uint32_t rep = 0; rep < reps && ok; ++rep) {
                                fill(input, n, 8);
                                memory.write<uint32_t>(state, 0);
                                const auto t0 = std::chrono::steady_clock::now();
                                ok = through(sym, array, n, 8, cmp2, 0, &why);
                                const auto t1 = std::chrono::steady_clock::now();
                                spent += std::chrono::duration<double, std::nano>(t1 - t0).count();
                                compared += calls();
                            }
                            best = std::min(best, spent);
                        }
                        printf("  %-9s %4u %-6s %9.0f ns a sort, %6.1f ns a comparison, %7.1f comparisons a "
                               "sort%s%s\n",
                               sym + 1, n, inputs[input], best / reps, compared ? best / compared : 0.0,
                               static_cast<double>(compared) / reps, ok ? "" : ": ", ok ? "" : why.c_str());
                    }
                }
            }
            return 0;
        }
