// Part of core/host/m32run.cpp: main's probe --planes-diff [FILE].
        // --planes-diff: the plane test's stand-in (IntersectAabbPlaneBounds)
        // against the guest's own machine code, on the same inputs, and on
        // everything either leaves behind -- r0-r15, the flags of the CPU and
        // of FPSCR, d0-d31 and the two words the function pushes -- not on r0
        // alone. The function does its singles with NEON on D registers, whose
        // upper lanes are whatever the registers held, so every case starts
        // from registers made up too, NaNs and denormals among them.
        //
        // The inputs are a xorshift's, with what can go wrong at the edges put
        // in on purpose: noughts of both signs, infinities, quiet and
        // signalling NaNs of both signs, denormals, small integers whose sums
        // cancel to an exact nought (the test is `< 0`), counts of nought, one,
        // below nought and a few thousand, and boxes and planes at addresses
        // that are not word aligned. Every third case has none of the specials,
        // and every fourth has planes whose distances let most boxes through,
        // so that the walk is long.
        //
        // With FILE, the guest's own answers are written there, a line a case:
        // `planes TRIAL R0 DIGEST`, the digest an FNV-1a over everything the
        // comparison compares but d8-d31. The crate's test
        // (rust/crates/ios32-interpreter/src/standin.rs) makes the same inputs
        // and holds the stand-in to that record, which is standin_cases.txt.
        if (do_planesdiff) {
            hdr("plane test differential");
            uint32_t entry = 0, entry_size = 0;
            {
                const uint32_t n_func = img.functionCount();
                const uint32_t* fstarts = img.functionStarts();
                std::vector<uint32_t> fs;
                for (uint32_t k = 0; k < n_func; ++k) fs.push_back(fstarts[k] & ~1u);
                std::sort(fs.begin(), fs.end());
                for (size_t k = 0; k + 1 < fs.size() && !entry; ++k) {
                    const uint32_t size = fs[k + 1] - fs[k];
                    for (const StandinCode& want : kStandinCodes) {
                        if (want.id != StandinId::IntersectAabbPlaneBounds || want.size != size) continue;
                        if (memory.regionEnd(fs[k]) < static_cast<uint64_t>(fs[k]) + size) continue;
                        if (ios32_image_code_hash(memory.host(fs[k]), size) != want.hash) continue;
                        entry = fs[k];
                        entry_size = size;
                        break;
                    }
                }
            }
            if (!entry) {
                printf("  no function in this image hashes to the plane test\n");
                return 2;
            }
            printf("  %#x, %u bytes\n", entry, entry_size);
            fflush(stdout);

            constexpr uint32_t kBase = 0x500A0000u, kSpan = 0x40000u;
            constexpr uint32_t kBox = kBase + 0x100u;       // six singles, maybe unaligned
            constexpr uint32_t kPlanes = kBase + 0x1000u;   // up to 4000 planes
            constexpr uint32_t kMostPlanes = 4000;
            constexpr uint32_t kStack = kBase + 0x3F000u;
            constexpr uint32_t kTrials = 3000;
            std::string perr;
            if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            GuestHeap probe_heap;
            probe_heap.init(&memory, kBase + 0x30000u, 0x4000u);
            ios32_standins_set_heap(&probe_heap);
            FILE* record = planesdiff_file.empty() ? nullptr : fopen(planesdiff_file.c_str(), "w");
            if (!planesdiff_file.empty() && !record) {
                fprintf(stderr, "error: cannot write %s\n", planesdiff_file.c_str());
                return 1;
            }

            uint64_t seed = 0x5851F42D4C957F2Dull;
            auto next = [&]() -> uint32_t {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                return static_cast<uint32_t>(seed >> 32);
            };
            auto bitsOf = [](float f) {
                uint32_t b;
                memcpy(&b, &f, sizeof b);
                return b;
            };
            // One single's bits. Each draw is its own statement: the order of
            // the calls is the record's, and C++ does not fix the order of the
            // operands of one expression.
            auto value = [&](bool plain) -> uint32_t {
                const uint32_t r = next();
                const uint32_t kind = plain ? 16 + r % 48 : r % 64;
                switch (kind) {
                    case 0: return 0;
                    case 1: return 0x80000000u;
                    case 2: return 0x7F800000u;
                    case 3: return 0xFF800000u;
                    case 4: {  // quiet NaN
                        const uint32_t s = next() & 0x80000000u;
                        const uint32_t p = next() & 0x3FFFFFu;
                        return s | 0x7FC00000u | p;
                    }
                    case 5: {  // signalling NaN
                        const uint32_t s = next() & 0x80000000u;
                        const uint32_t p = 1 + next() % 0x3FFFFFu;
                        return s | 0x7F800000u | p;
                    }
                    case 6: {  // denormal, or a nought
                        const uint32_t s = next() & 0x80000000u;
                        const uint32_t m = next() & 0x7FFFFFu;
                        return s | m;
                    }
                    case 7: return bitsOf(static_cast<float>(static_cast<int32_t>(next() % 17) - 8) / 2.0f);
                    default:
                        if (kind < 16) return bitsOf(static_cast<float>(static_cast<int32_t>(next() % 9) - 4));
                        {
                            const uint32_t s = next() & 0x80000000u;
                            const uint32_t e = 117 + next() % 21;
                            const uint32_t m = next() & 0x7FFFFFu;
                            return s | (e << 23) | m;
                        }
                }
            };
            auto fnv = [](uint64_t h, const void* p, size_t n) {
                const uint8_t* b = static_cast<const uint8_t*>(p);
                for (size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 0x100000001B3ull;
                return h;
            };
            // What the record keeps of a state: r0-r15, the CPU's flags, d0-d7,
            // FPSCR's flags and the two words below the stack.
            auto digest = [&](const CpuState& s, uint32_t lo, uint32_t hi) {
                uint64_t h = 0xCBF29CE484222325ull;
                h = fnv(h, s.r, 16 * 4);
                const uint8_t f[4] = {s.n, s.z, s.c, s.v};
                h = fnv(h, f, 4);
                h = fnv(h, s.d, 8 * 8);
                const uint8_t g[4] = {s.fn, s.fz, s.fc, s.fv};
                h = fnv(h, g, 4);
                h = fnv(h, &lo, 4);
                h = fnv(h, &hi, 4);
                return h;
            };

            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
            uint64_t cases = 0, same = 0, inside = 0, planes_run = 0, guest_steps = 0;
            double guest_ns = 0, mine_ns = 0;
            for (uint32_t trial = 0; trial < kTrials; ++trial) {
                const bool plain = trial % 3 == 0;
                const bool passing = trial % 4 == 1;
                uint32_t count;
                switch (next() % 16) {
                    case 0: count = 0; break;
                    case 1: count = 1; break;
                    case 2: count = static_cast<uint32_t>(-static_cast<int32_t>(1 + next() % 5)); break;
                    case 3: count = 0x80000000u | next(); break;
                    case 4: count = 6; break;
                    case 5: count = 1000 + next() % 3000; break;
                    default: count = 1 + next() % 64; break;
                }
                const uint32_t box_skew = next() % 8 == 0 ? 1 + next() % 3 : 0;
                const uint32_t planes_skew = next() % 8 == 0 ? 1 + next() % 3 : 0;
                const uint32_t box = kBox + box_skew, planes = kPlanes + planes_skew;
                for (uint32_t k = 0; k < 6; ++k) memory.write<uint32_t>(box + k * 4, value(plain));
                const uint32_t written = static_cast<int32_t>(count) <= 0 ? 0 : std::min(count, kMostPlanes);
                for (uint32_t i = 0; i < written; ++i) {
                    for (uint32_t k = 0; k < 3; ++k) memory.write<uint32_t>(planes + i * 16 + k * 4, value(plain));
                    uint32_t w;
                    if (passing && next() % 16 != 0) {
                        w = bitsOf(static_cast<float>(1000 + next() % 1000));
                    } else {
                        w = value(plain);
                    }
                    memory.write<uint32_t>(planes + i * 16 + 12, w);
                }
                // The registers it starts from: r3-r12, d0-d7 (two singles
                // each, the lower lane first), the CPU's flags and FPSCR's.
                CpuState pre = probe.cpu();
                for (uint32_t k = 3; k < 13; ++k) pre.r[k] = next();
                for (uint32_t k = 0; k < 8; ++k) {
                    const uint32_t lo = value(false);
                    const uint32_t hi = value(false);
                    pre.d[k] = (static_cast<uint64_t>(hi) << 32) | lo;
                }
                const uint32_t flags = next();
                pre.n = flags & 1;
                pre.z = (flags >> 1) & 1;
                pre.c = (flags >> 2) & 1;
                pre.v = (flags >> 3) & 1;
                pre.fn = (flags >> 4) & 1;
                pre.fz = (flags >> 5) & 1;
                pre.fc = (flags >> 6) & 1;
                pre.fv = (flags >> 7) & 1;
                pre.r[0] = box;
                pre.r[1] = planes;
                pre.r[2] = count;
                pre.sp() = kStack;
                pre.lr() = kReturnSentinel;
                pre.pc() = entry;

                // The guest's own function, which is the oracle.
                memory.write<uint32_t>(kStack - 8, 0xDEADBEEFu);
                memory.write<uint32_t>(kStack - 4, 0xDEADBEEFu);
                probe.cpu() = pre;
                const uint64_t steps0 = probe.steps();
                auto g0 = std::chrono::steady_clock::now();
                const StopReason r = probe.call(entry, {box, planes, count}, 1ull << 40);
                guest_ns += std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - g0).count();
                guest_steps += probe.steps() - steps0;
                if (r != StopReason::Returned) {
                    printf("  case %u: the guest's own copy stopped with %s\n", trial, stopReasonName(r));
                    return 1;
                }
                const CpuState guest = probe.cpu();
                const uint32_t guest_lo = memory.read<uint32_t>(kStack - 8);
                const uint32_t guest_hi = memory.read<uint32_t>(kStack - 4);
                const uint64_t want = digest(guest, guest_lo, guest_hi);
                if (record) {
                    fprintf(record, "planes %u %08x %016llx\n", trial, guest.r[0], (unsigned long long)want);
                }

                // This side's, asked exactly as a real call asks it.
                memory.write<uint32_t>(kStack - 8, 0xDEADBEEFu);
                memory.write<uint32_t>(kStack - 4, 0xDEADBEEFu);
                CpuState mine = pre;
                ++cases;
                // Under the guest's FPSCR mode in the host's FPCR, as a call
                // inside a run makes it (ios32/fp_mode.h): the guest's own copy
                // above ran under it, and default NaN and flush to zero are in
                // what the stand-in's host instructions answer. Outside a run
                // FPCR is the host's, so it is put in here and taken out after.
                const uint64_t host_fpcr = fpcrRead();
                if (fpMode()) fpcrWrite(fpcrMirroring(host_fpcr, mine.fpscr));
                auto m0 = std::chrono::steady_clock::now();
                const uint32_t ran = ios32_standin_run(uint32_t(StandinId::IntersectAabbPlaneBounds),
                                                       reinterpret_cast<Ios32Cpu*>(&mine), memory.base(),
                                                       &detail::g_mwatch_lo, &detail::g_mwatch_hi, nullptr);
                mine_ns += std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - m0).count();
                if (fpMode()) fpcrWrite(host_fpcr);
                if (ran != IOS32_STANDIN_ANSWERED) {
                    printf("  case %u was not answered (%u), which this one may not do\n", trial, ran);
                    return 1;
                }
                const uint32_t mine_lo = memory.read<uint32_t>(kStack - 8);
                const uint32_t mine_hi = memory.read<uint32_t>(kStack - 4);
                std::string why;
                char line[160];
                for (uint32_t k = 0; k < 16; ++k) {
                    if (guest.r[k] == mine.r[k]) continue;
                    snprintf(line, sizeof line, " r%u guest %08x stand-in %08x;", k, guest.r[k], mine.r[k]);
                    why += line;
                }
                if (guest.n != mine.n || guest.z != mine.z || guest.c != mine.c || guest.v != mine.v) {
                    snprintf(line, sizeof line, " nzcv guest %d%d%d%d stand-in %d%d%d%d;", guest.n, guest.z,
                             guest.c, guest.v, mine.n, mine.z, mine.c, mine.v);
                    why += line;
                }
                if (guest.fn != mine.fn || guest.fz != mine.fz || guest.fc != mine.fc || guest.fv != mine.fv) {
                    snprintf(line, sizeof line, " fpscr nzcv guest %d%d%d%d stand-in %d%d%d%d;", guest.fn,
                             guest.fz, guest.fc, guest.fv, mine.fn, mine.fz, mine.fc, mine.fv);
                    why += line;
                }
                for (uint32_t k = 0; k < 32; ++k) {
                    if (guest.d[k] == mine.d[k]) continue;
                    snprintf(line, sizeof line, " d%u guest %016llx stand-in %016llx;", k,
                             (unsigned long long)guest.d[k], (unsigned long long)mine.d[k]);
                    why += line;
                }
                if (guest_lo != mine_lo || guest_hi != mine_hi) {
                    snprintf(line, sizeof line, " pushed guest %08x %08x stand-in %08x %08x;", guest_lo, guest_hi,
                             mine_lo, mine_hi);
                    why += line;
                }
                if (!why.empty()) {
                    printf("  case %u DISAGREES (count %d, box %#x, planes %#x):%s\n", trial,
                           static_cast<int32_t>(count), box, planes, why.c_str());
                    return 1;
                }
                ++same;
                inside += guest.r[0];
                planes_run += static_cast<int32_t>(count) > 0 ? guest.r[3] + (guest.r[0] ? 0 : 1) : 0;
            }
            if (record) fclose(record);
            ios32_standins_set_heap(nullptr);
            printf("  %llu cases, %llu identical (%llu inside, %llu planes tested)\n", (unsigned long long)cases,
                   (unsigned long long)same, (unsigned long long)inside, (unsigned long long)planes_run);
            printf("    interpreted %8.2f ms (%llu guest instructions, %.1f a plane), stand-in %8.2f ms, %.1fx\n",
                   guest_ns / 1e6, (unsigned long long)guest_steps,
                   planes_run ? (double)guest_steps / (double)planes_run : 0.0, mine_ns / 1e6,
                   mine_ns > 0 ? guest_ns / mine_ns : 0.0);
            return same == cases && same ? 0 : 2;
        }
