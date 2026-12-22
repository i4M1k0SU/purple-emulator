// Part of core/host/m32run.cpp: main's probes --resamplediff and --haardiff.
        // --resample-diff: the stand-in that is matched by its own machine
        // code, against the code it was read from.
        //
        // It has to find its own entry, because there is no symbol to find it
        // by -- the function is a local in a stripped app. So this walks the
        // image's function starts, sizes each function from the next one, and
        // hashes it: the same scan the builders make, done here over the
        // loaded bytes.
        if (do_resamplediff) {
            hdr("resample differential");
            uint32_t entry = 0, entry_size = 0;
            const uint32_t n_func = img.functionCount();
            const uint32_t* fstarts = img.functionStarts();
            std::vector<uint32_t> fs;
            for (uint32_t k = 0; k < n_func; ++k) fs.push_back(fstarts[k] & ~1u);
            std::sort(fs.begin(), fs.end());
            for (size_t k = 0; k + 1 < fs.size() && !entry; ++k) {
                const uint32_t size = fs[k + 1] - fs[k];
                for (const StandinCode& want : kStandinCodes) {
                    if (want.size != size) continue;
                    if (memory.regionEnd(fs[k]) <
                        static_cast<uint64_t>(fs[k]) + size) {
                        continue;
                    }
                    if (ios32_image_code_hash(memory.host(fs[k]), size) != want.hash) continue;
                    entry = fs[k];
                    entry_size = size;
                    break;
                }
            }
            if (!entry) {
                printf("  no function in this image hashes to one on the list\n");
                return 2;
            }
            printf("  %#x, %u bytes\n", entry, entry_size);
            fflush(stdout);

            constexpr uint32_t kBase = 0x50070000u, kSpan = 0x20000u;
            constexpr uint32_t kFmt = kBase;              // 48 bytes
            constexpr uint32_t kPar = kBase + 0x100u;     // 28 bytes
            constexpr uint32_t kRow0 = kBase + 0x1000u;   // 1024 pixels
            constexpr uint32_t kRow1 = kBase + 0x2000u;
            constexpr uint32_t kDst = kBase + 0x3000u;    // 1024 pixels
            constexpr uint32_t kMine = kBase + 0x4000u;   // this side's answer
            constexpr uint32_t kPixels = 1024;
            constexpr uint32_t kStack = kBase + 0x10000u;
            std::string rerr;
            if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &rerr) ||
                !memory.commit(&rerr)) {
                fprintf(stderr, "error: %s\n", rerr.c_str());
                return 1;
            }
            GuestHeap probe_heap;
            probe_heap.init(&memory, kBase + 0x14000u, 0x4000u);
            ios32_standins_set_heap(&probe_heap);

            uint64_t seed = 0x243F6A8885A308D3ull;
            auto next = [&]() -> uint32_t {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                return static_cast<uint32_t>(seed >> 32);
            };
            // Four (lo, in, mask) triples, in the order the guest reads them.
            // The formats are the ones a camera pipeline of this era actually
            // uses, plus deliberately awkward ones: a channel of one bit, a
            // channel whose mask does not cover what the shift produces, and a
            // format where two channels overlap. What can be wrong here is a
            // shift or a truncation, and those show at the edges.
            struct Fmt { uint32_t lo[4], in[4], mask[4]; };
            auto put = [&](uint32_t at, uint32_t v) { memory.write<uint32_t>(at, v); };
            auto writeFmt = [&](const Fmt& f) {
                // Channel 1 first, then 0, then 3, then 2 -- the layout the
                // disassembly reads, which is not the order of the channels.
                put(kFmt + 0x00, f.lo[1]); put(kFmt + 0x04, f.in[1]);
                put(kFmt + 0x08, f.mask[1]);
                put(kFmt + 0x0c, f.lo[0]); put(kFmt + 0x10, f.in[0]);
                put(kFmt + 0x14, f.mask[0]);
                put(kFmt + 0x18, f.lo[3]); put(kFmt + 0x1c, f.in[3]);
                put(kFmt + 0x20, f.mask[3]);
                put(kFmt + 0x24, f.lo[2]); put(kFmt + 0x28, f.in[2]);
                put(kFmt + 0x2c, f.mask[2]);
            };
            const Fmt kFmts[] = {
                // RGBA8888
                {{0, 0, 0, 0}, {0, 8, 16, 24},
                 {0xff, 0xff00, 0xff0000, 0xff000000u}},
                // RGB565
                {{3, 2, 3, 0}, {11, 5, 0, 0},
                 {0xf800, 0x7e0, 0x1f, 0}},
                // RGBA5551, one of them a single bit
                {{3, 3, 3, 7}, {11, 6, 1, 0},
                 {0xf800, 0x7c0, 0x3e, 1}},
                // Deliberately awkward: shifts past a byte and a mask that
                // covers less than the shift produces.
                {{1, 5, 0, 4}, {20, 12, 3, 27},
                 {0x0ff00000u, 0x000ff000u, 0x7f8, 0xf8000000u}},
            };

            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
            uint64_t cases = 0, same = 0;
            double guest_ns = 0, mine_ns = 0;
            uint64_t guest_steps = 0;
            for (int trial = 0; trial < 4000; ++trial) {
                writeFmt(kFmts[next() % 4]);
                for (uint32_t i = 0; i < kPixels; ++i) {
                    memory.write<uint32_t>(kRow0 + i * 4, next());
                    memory.write<uint32_t>(kRow1 + i * 4, next());
                }
                // Enough room that ix+1 stays inside the row, which is what
                // the caller guarantees and what the guest's copy assumes.
                const uint32_t count = 1 + next() % 200;
                const uint32_t dx = 1 + next() % 0x20000;
                const uint32_t span = (uint64_t)dx * count >> 16;
                const uint32_t ix0 =
                    span + 2 >= kPixels ? 0 : next() % (kPixels - span - 2);
                // Fractions that include both ends exactly.
                const uint32_t x = (ix0 << 16) |
                                   (next() % 4 == 0 ? 0 : next() & 0xffff);
                const uint32_t fy = next() % 5 == 0
                                        ? (next() % 2 ? 0u : 0x10000u)
                                        : (next() & 0xffff);
                auto writePar = [&](uint32_t dst) {
                    put(kPar + 0x00, dst);
                    put(kPar + 0x04, kRow0);
                    put(kPar + 0x08, kRow1);
                    put(kPar + 0x0c, count);
                    put(kPar + 0x10, x);
                    put(kPar + 0x14, dx);
                    put(kPar + 0x18, fy);
                };
                for (uint32_t i = 0; i < kPixels; ++i) {
                    memory.write<uint32_t>(kDst + i * 4, 0xdeadbeef);
                    memory.write<uint32_t>(kMine + i * 4, 0xdeadbeef);
                }

                // The guest's own function, which is the oracle.
                writePar(kDst);
                probe.cpu().sp() = kStack;
                const uint64_t steps0 = probe.steps();
                auto g0 = std::chrono::steady_clock::now();
                const StopReason r = probe.call(entry, {kFmt, kPar}, budget);
                guest_ns += std::chrono::duration<double, std::nano>(
                                std::chrono::steady_clock::now() - g0).count();
                guest_steps += probe.steps() - steps0;
                if (r != StopReason::Returned) {
                    printf("  case %d: the guest's own copy stopped with %s\n",
                           trial, stopReasonName(r));
                    return 1;
                }
                const uint32_t guest_dst = memory.read<uint32_t>(kPar + 0x00);

                // And this side's, asked exactly as a real call would ask it.
                writePar(kMine);
                CpuState mine{};
                mine.r[0] = kFmt;
                mine.r[1] = kPar;
                mine.pc() = entry;
                ++cases;
                auto m0 = std::chrono::steady_clock::now();
                const bool ran =
                    ios32_standin_run(uint32_t(StandinId::BilinearRowResample),
                                      reinterpret_cast<Ios32Cpu*>(&mine), memory.base(),
                                      &detail::g_mwatch_lo, &detail::g_mwatch_hi,
                                      nullptr) == IOS32_STANDIN_ANSWERED;
                mine_ns += std::chrono::duration<double, std::nano>(
                               std::chrono::steady_clock::now() - m0).count();
                if (!ran) {
                    printf("  case %d DECLINED, which this one may not do\n",
                           trial);
                    return 1;
                }
                // The struct is not touched by either side: the guest keeps
                // the destination, the count and the coordinate in stack slots
                // and never stores them back. Checked, because a stand-in that
                // wrote them would be a change the caller can see -- and the
                // first version of this one did.
                bool ok = memory.read<uint32_t>(kPar + 0x00) == kMine &&
                          memory.read<uint32_t>(kPar + 0x0c) == count &&
                          guest_dst == kDst;
                if (!ok) {
                    printf("  case %d: the params struct was written: dst %#x "
                           "(want %#x), count %u (want %u), guest dst %#x\n",
                           trial, memory.read<uint32_t>(kPar + 0x00), kMine,
                           memory.read<uint32_t>(kPar + 0x0c), count, guest_dst);
                }
                for (uint32_t i = 0; ok && i < count; ++i) {
                    const uint32_t a = memory.read<uint32_t>(kDst + i * 4);
                    const uint32_t b = memory.read<uint32_t>(kMine + i * 4);
                    if (a == b) continue;
                    printf("  case %d DISAGREES at pixel %u: guest %08x, "
                           "stand-in %08x (count %u, x %08x, dx %08x, fy %08x)\n",
                           trial, i, a, b, count, x, dx, fy);
                    ok = false;
                }
                if (!ok) return 1;
                // And nothing past the row, which the guest does not write
                // either.
                if (memory.read<uint32_t>(kMine + count * 4) != 0xdeadbeef) {
                    printf("  case %d wrote past the row it was given\n", trial);
                    return 1;
                }
                ++same;
            }
            printf("  %llu cases, %llu identical\n", (unsigned long long)cases,
                   (unsigned long long)same);
            printf("    interpreted %8.2f ms (%llu guest instructions, %.0f a "
                   "call), stand-in %8.2f ms, %.1fx\n",
                   guest_ns / 1e6, (unsigned long long)guest_steps,
                   (double)guest_steps / (double)cases, mine_ns / 1e6,
                   mine_ns > 0 ? guest_ns / mine_ns : 0.0);
            return same ? 0 : 2;
        }

        // --haar-diff: the stand-in against the function it stands in for.
        //
        // Both answers come out of this one process. The guest's own machine
        // code is run by the interpreter, with the stand-in switched off for
        // the whole run so that the loop cannot take it -- see the setenv at
        // the top of main, which is the same IOS32_NO_STANDINS a device uses. The
        // other answer is asked of ios32_standin_run directly, which is the
        // exact code a real call would reach.
        //
        // The cases are made up on purpose. A cascade read off a camera visits
        // a narrow part of the space: weights of a handful of values, sums
        // that never come near overflowing a float's mantissa, a third
        // rectangle that is either always there or never. What can be wrong
        // here is an offset, a sign, or a comparison at a boundary, and those
        // show at the edges -- so the tree, the weights and the sums are drawn
        // from a spread that includes zero, negatives, exact ties against the
        // threshold, and sums large enough that float rounding decides the
        // branch.
        if (do_haardiff) {
            hdr("haar differential");
            uint32_t entry = 0;
            for (uint32_t k = 0; k < img.substitutionCount(); ++k) {
                if (img.substitutions()[k].id ==
                    static_cast<uint32_t>(StandinId::IcvEvalHidHaarClassifier)) {
                    entry = img.substitutions()[k].addr & ~1u;
                }
            }
            if (!entry) {
                printf("  this image carries no icvEvalHidHaarClassifier\n");
                return 2;
            }
            // The bytes as loaded, hashed the way the stand-in hashes them.
            // An image whose __text was rewritten on the way in -- a fixup, a
            // stub patched, anything at all -- would make the stand-in decline
            // for a reason nobody could see from outside it.
            printf("  %#x, %u bytes, code hash %016llx\n", entry, kHaarEvalBytes,
                   (unsigned long long)ios32_image_code_hash(memory.host(entry),
                                                           kHaarEvalBytes));
            constexpr uint32_t kBase = 0x50060000u, kSpan = 0x10000u;
            constexpr uint32_t kIntegral = kBase;          // 2048 ints
            constexpr uint32_t kIntegralWords = 2048;
            constexpr uint32_t kNodes = kBase + 0x4000u;   // up to 16 nodes
            constexpr uint32_t kAlpha = kBase + 0x5000u;   // 32 floats
            constexpr uint32_t kClassifier = kBase + 0x6000u;
            constexpr uint32_t kStack = kBase + 0x8000u;
            std::string herr;
            if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &herr) ||
                !memory.commit(&herr)) {
                fprintf(stderr, "error: %s\n", herr.c_str());
                return 1;
            }
            // The stand-in allocates nothing, but ios32_standin_run refuses to
            // run any stand-in without a session heap: no session, no
            // stand-ins, which is the gate the loop asks too.
            GuestHeap probe_heap;
            probe_heap.init(&memory, kBase + 0xA000u, 0x4000u);
            ios32_standins_set_heap(&probe_heap);

            uint64_t seed = 0x9E3779B97F4A7C15ull;
            auto next = [&]() -> uint32_t {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                return static_cast<uint32_t>(seed >> 32);
            };
            auto putf = [&](uint32_t at, float f) {
                uint32_t bits;
                memcpy(&bits, &f, sizeof bits);
                memory.write<uint32_t>(at, bits);
            };
            // A spread rather than a range: the interesting values for a
            // weight are the ones a cascade actually uses (small, signed,
            // often exactly +/-1 or a simple ratio) and the ones that would
            // catch a sign or an offset error.
            auto weight = [&]() -> float {
                static const float kPool[] = {1.0f,   -1.0f, 2.0f,  -2.0f,
                                              0.5f,   0.0f,  -0.25f, 3.0f,
                                              -1.5f,  0.125f};
                return kPool[next() % (sizeof kPool / sizeof kPool[0])];
            };

            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
            uint64_t cases = 0, same = 0, declined = 0;
            // Timed as well as compared. The two arms run the same cases in
            // the same order on the same data, so what separates them is the
            // engine and nothing else -- and the ratio is the whole reason the
            // stand-in exists. The setup is outside both clocks.
            double guest_ns = 0, mine_ns = 0;
            uint64_t guest_steps = 0;
            for (int trial = 0; trial < 20000; ++trial) {
                for (uint32_t i = 0; i < kIntegralWords; ++i) {
                    // Small sums most of the time, enormous ones sometimes:
                    // a float has 24 bits of mantissa and an integral image
                    // of a big frame runs past it, which is where the guest's
                    // vcvt.f32.s32 starts rounding and this side must round
                    // the same way.
                    const uint32_t r = next();
                    const int32_t v = (r % 8 == 0)
                                          ? static_cast<int32_t>(r)
                                          : static_cast<int32_t>(r % 4096) -
                                                2048;
                    memory.write<uint32_t>(kIntegral + i * 4,
                                        static_cast<uint32_t>(v));
                }
                const uint32_t n_nodes = 1 + next() % 5;
                for (uint32_t k = 0; k < n_nodes; ++k) {
                    const uint32_t node = kNodes + k * 76;
                    for (uint32_t r = 0; r < 3; ++r) {
                        const uint32_t rect = node + r * 20;
                        // The third rectangle is optional and its absence is a
                        // null first corner, which is the branch in the guest's
                        // copy this has to reach from both sides.
                        if (r == 2 && next() % 2 == 0) {
                            memory.write<uint32_t>(rect + 0, 0);
                            memory.write<uint32_t>(rect + 4, 0);
                            memory.write<uint32_t>(rect + 8, 0);
                            memory.write<uint32_t>(rect + 12, 0);
                            putf(rect + 16, 0.0f);
                            continue;
                        }
                        for (uint32_t c = 0; c < 4; ++c) {
                            // A corner pointer with room for the offset added
                            // to it, so that no case reads outside the block.
                            const uint32_t at =
                                kIntegral + (next() % (kIntegralWords / 2)) * 4;
                            memory.write<uint32_t>(rect + c * 4, at);
                        }
                        putf(rect + 16, weight());
                    }
                    // Sometimes a threshold that lands exactly where the
                    // comparison changes its mind.
                    putf(node + 64,
                         next() % 4 == 0
                             ? 0.0f
                             : static_cast<float>(
                                   static_cast<int32_t>(next() % 2001) - 1000));
                    // Children: a later node, or a leaf. The last node is
                    // always two leaves, so the walk ends.
                    const bool last = k + 1 >= n_nodes;
                    const int32_t leaf_l = -static_cast<int32_t>(next() % 16);
                    const int32_t leaf_r = -static_cast<int32_t>(next() % 16);
                    const int32_t kid = static_cast<int32_t>(k + 1);
                    memory.write<uint32_t>(
                        node + 68,
                        static_cast<uint32_t>(last || next() % 2 ? leaf_l : kid));
                    memory.write<uint32_t>(
                        node + 72,
                        static_cast<uint32_t>(last || next() % 2 ? leaf_r : kid));
                }
                for (uint32_t i = 0; i < 32; ++i)
                    putf(kAlpha + i * 4,
                         static_cast<float>(static_cast<int32_t>(next() % 200) -
                                            100) /
                             8.0f);
                memory.write<uint32_t>(kClassifier + 0, n_nodes);
                memory.write<uint32_t>(kClassifier + 4, kNodes);
                memory.write<uint32_t>(kClassifier + 8, kAlpha);

                const uint32_t off = next() % (kIntegralWords / 4);
                float vnf_f = static_cast<float>(
                                  static_cast<int32_t>(next() % 4001) - 2000) /
                              16.0f;
                if (next() % 8 == 0) vnf_f = 0.0f;
                uint32_t vnf;
                memcpy(&vnf, &vnf_f, sizeof vnf);

                // The guest's own function, which is the oracle.
                probe.cpu().sp() = kStack;
                const uint64_t steps0 = probe.steps();
                auto g0 = std::chrono::steady_clock::now();
                const StopReason r =
                    probe.call(entry, {kClassifier, vnf, off}, budget);
                guest_ns += std::chrono::duration<double, std::nano>(
                                std::chrono::steady_clock::now() - g0).count();
                guest_steps += probe.steps() - steps0;
                if (r != StopReason::Returned) {
                    printf("  case %d: the guest's own copy stopped with %s\n",
                           trial, stopReasonName(r));
                    return 1;
                }
                const uint32_t want = probe.cpu().r[0];

                // And this side's, asked exactly as a real call would ask it.
                CpuState mine{};
                mine.r[0] = kClassifier;
                mine.r[1] = vnf;
                mine.r[2] = off;
                mine.pc() = entry;
                ++cases;
                auto m0 = std::chrono::steady_clock::now();
                const bool ran =
                    ios32_standin_run(uint32_t(StandinId::IcvEvalHidHaarClassifier),
                                      reinterpret_cast<Ios32Cpu*>(&mine), memory.base(),
                                      &detail::g_mwatch_lo, &detail::g_mwatch_hi,
                                      nullptr) == IOS32_STANDIN_ANSWERED;
                mine_ns += std::chrono::duration<double, std::nano>(
                               std::chrono::steady_clock::now() - m0).count();
                if (!ran) {
                    ++declined;
                    continue;
                }
                if (mine.r[0] == want) {
                    ++same;
                    continue;
                }
                float a, b;
                memcpy(&a, &want, sizeof a);
                memcpy(&b, &mine.r[0], sizeof b);
                printf("  case %d DISAGREES: guest %08x (%g), stand-in %08x "
                       "(%g); %u nodes, offset %u, vnf %g\n",
                       trial, want, a, mine.r[0], b, n_nodes, off, vnf_f);
                return 1;
            }
            printf("  %llu cases, %llu identical, %llu declined\n",
                   (unsigned long long)cases, (unsigned long long)same,
                   (unsigned long long)declined);
            if (same) {
                printf("    interpreted %8.2f ms (%llu guest instructions, "
                       "%.0f a call), stand-in %8.2f ms, %.1fx\n",
                       guest_ns / 1e6, (unsigned long long)guest_steps,
                       (double)guest_steps / (double)cases, mine_ns / 1e6,
                       mine_ns > 0 ? guest_ns / mine_ns : 0.0);
            }
            // Declining is safe and is the answer for a build this side has
            // not read -- but a run where every case declined has compared
            // nothing, and would pass silently.
            if (!same) {
                printf("  nothing was compared\n");
                return 2;
            }
            return 0;
        }
