// Part of core/host/m32run.cpp: main's probes --hash-diff [FILE] and --hash-bench [N].
        // --hash-diff: the hash lookup's stand-in (DenseHashFindInt) against
        // the guest's own machine code -- find and the two functions it calls
        // -- on the same made-up tables, and on everything either leaves
        // behind: r0-r15, the flags of the CPU and of FPSCR, d0-d31, and the
        // whole of the window the cases live in, stack and iterator included,
        // byte for byte. A call the stand-in declines must have written
        // nothing and changed no register, and may be declined only where the
        // stand-in says it would: a read inside the stack words the call
        // writes, a call the guest's own copy did not return from (a read
        // that faults, a table with no empty bucket and not the key), or a
        // walk longer than any table makes.
        //
        // The tables are a xorshift's, with what can go wrong put in on
        // purpose: bucket counts of nought, one, any number up to 300 and
        // powers of two up to 16,384; empty and deleted keys of nought, -1,
        // INT_MAX, -2, one and anything, the deleted key the empty one; the
        // use_deleted byte nought, one, 0x80 and nought under garbage; full
        // tables, empty ones and every eighth between, with small keys so that
        // they collide; a key that is in the table, absent, the empty key or
        // the deleted one; an empty table (num_elements == num_deleted); and
        // a table, key or iterator at an address that is not word aligned.
        //
        // With FILE, the guest's own answers are written there, a line a case:
        // `hash TRIAL answered DIGEST` or `hash TRIAL declined -`, the digest
        // an FNV-1a over r0-r15, the CPU's flags, d0-d7, FPSCR's flags, the
        // sixteen bytes the iterator is in and the sixteen words below the
        // stack. The crate's test (rust/crates/ios32-interpreter/src/standin.rs)
        // makes the same tables and holds the stand-in to that record, which
        // is standin_cases.txt.
        //
        // --hash-bench [N]: N lookups (20,000 by default) of a table like the
        // ones a guest keeps its objects in, by a routine written here that
        // calls find through a register -- the arrival the loop answers -- and
        // as many asked of find from the host (Interpreter::call); for keys in
        // the table and keys not in it, and for the routine calling a function
        // that only returns, which counts the routine's own instructions (not
        // its time: that function is lowered where the guest arrives, and an
        // arrival there costs what find's own does not). Run
        // with IOS32_NO_STANDINS=1 and without: the interpreter here is told
        // of the stand-in (addStandin) whether or not the image carries it.
        if (do_hashdiff || hashbench_calls) {
            hdr(do_hashdiff ? "hash lookup differential" : "hash lookup bench");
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
                        if (want.id != StandinId::DenseHashFindInt || want.size != size) continue;
                        if (memory.regionEnd(fs[k]) < static_cast<uint64_t>(fs[k]) + size) continue;
                        if (ios32_image_code_hash(memory.host(fs[k]), size) != want.hash) continue;
                        entry = fs[k];
                        entry_size = size;
                        break;
                    }
                }
            }
            if (!entry) {
                printf("  no function in this image hashes to the hash lookup\n");
                return 2;
            }
            printf("  %#x, %u bytes\n", entry, entry_size);
            fflush(stdout);

            constexpr uint32_t kBase = 0x50100000u, kSpan = 0x80000u;
            constexpr uint32_t kHt = kBase + 0x100u;        // the table's 40 bytes, maybe unaligned
            constexpr uint32_t kKey = kBase + 0x200u;
            constexpr uint32_t kIt = kBase + 0x300u;        // the iterator's 12, in 16
            constexpr uint32_t kBuckets = kBase + 0x1000u;  // up to 16,384 of eight bytes
            constexpr uint32_t kMostBuckets = 16384;
            constexpr uint32_t kStack = kBase + 0x3F000u;
            constexpr uint32_t kTrials = 4000;
            // A walk the stand-in may decline as too long: more guest
            // instructions than its 65,536 probes take.
            constexpr uint64_t kLongWalk = 500000;
            constexpr uint64_t kBudget = 2000000;
            std::string herr;
            if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &herr) || !memory.commit(&herr)) {
                fprintf(stderr, "error: %s\n", herr.c_str());
                return 1;
            }
            GuestHeap probe_heap;
            probe_heap.init(&memory, kBase + 0x30000u, 0x4000u);
            ios32_standins_set_heap(&probe_heap);

            uint64_t seed = 0x2545F4914F6CDD1Dull;
            auto next = [&]() -> uint32_t {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                return static_cast<uint32_t>(seed >> 32);
            };
            auto fnv = [](uint64_t h, const void* p, size_t n) {
                const uint8_t* b = static_cast<const uint8_t*>(p);
                for (size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 0x100000001B3ull;
                return h;
            };
            auto put = [&](uint32_t at, uint32_t v) { memory.write<uint32_t>(at, v); };
            // Jenkins' 32-bit integer mix, as google's sparsehash spells it.
            auto jenkins = [](uint32_t a) {
                a = (a + 0x7ed55d16u) + (a << 12);
                a = (a ^ 0xc761c23cu) ^ (a >> 19);
                a = (a + 0x165667b1u) + (a << 5);
                a = (a + 0xd3a2646cu) ^ (a << 9);
                a = (a + 0xfd7046c5u) + (a << 3);
                a = (a ^ 0xb55a4f09u) ^ (a >> 16);
                return a;
            };

            if (do_hashdiff) {
                FILE* record = hashdiff_file.empty() ? nullptr : fopen(hashdiff_file.c_str(), "w");
                if (!hashdiff_file.empty() && !record) {
                    fprintf(stderr, "error: cannot write %s\n", hashdiff_file.c_str());
                    return 1;
                }
                // What the record keeps of a state: the registers, both sets
                // of flags, d0-d7, the iterator's sixteen bytes and the
                // sixteen words below the stack.
                auto digest = [&](const CpuState& s) {
                    uint64_t h = 0xCBF29CE484222325ull;
                    h = fnv(h, s.r, 16 * 4);
                    const uint8_t f[4] = {s.n, s.z, s.c, s.v};
                    h = fnv(h, f, 4);
                    h = fnv(h, s.d, 8 * 8);
                    const uint8_t g[4] = {s.fn, s.fz, s.fc, s.fv};
                    h = fnv(h, g, 4);
                    h = fnv(h, memory.host(kIt), 16);
                    h = fnv(h, memory.host(kStack - 64), 64);
                    return h;
                };
                std::vector<uint8_t> before(kSpan), guest_after(kSpan);
                Interpreter probe(img, memory, loader);
                probe.setUseRecompiler(false);
                probe.setRecompilerInner(false);
                uint64_t cases = 0, same = 0, found = 0, absent = 0, empty_tables = 0;
                uint64_t declined_alias = 0, declined_stuck = 0, declined_long = 0, guest_steps = 0;
                double guest_ns = 0, mine_ns = 0;
                const uint64_t looked0 = ios32_standin_bytes(uint32_t(StandinId::DenseHashFindInt));
                for (uint32_t trial = 0; trial < kTrials; ++trial) {
                    // The table. Each draw is its own statement: the order of
                    // the calls is the record's, and C++ does not fix the order
                    // of the operands of one expression.
                    uint32_t nb;
                    switch (next() % 32) {
                        case 0: nb = 0; break;
                        case 1: nb = 1; break;
                        case 2: case 3: nb = 1 + next() % 300; break;
                        case 4: nb = kMostBuckets; break;
                        default: nb = 1u << (next() % 13); break;
                    }
                    uint32_t empty;
                    switch (next() % 4) {
                        case 0: empty = 0; break;
                        case 1: empty = 0xFFFFFFFFu; break;
                        case 2: empty = 0x7FFFFFFFu; break;
                        default: empty = next(); break;
                    }
                    uint32_t deleted;
                    switch (next() % 4) {
                        case 0: deleted = 0xFFFFFFFEu; break;
                        case 1: deleted = empty; break;
                        case 2: deleted = next(); break;
                        default: deleted = 1; break;
                    }
                    // The use_deleted byte, and the three bytes after it.
                    uint32_t use_deleted;
                    switch (next() % 4) {
                        case 0: use_deleted = 0; break;
                        case 1: use_deleted = 1; break;
                        case 2: use_deleted = 0x80; break;
                        default: use_deleted = next() & 0xFFFFFF00u; break;
                    }
                    const uint32_t num_deleted = next() % 3 == 0 ? 0 : 1 + next() % 8;
                    const uint32_t num_elements = next() % 10 == 0 ? num_deleted : num_deleted + 1 + next() % 1000;
                    // Eighths of the buckets in use; eight is every one.
                    const uint32_t fill = next() % 32 == 0 ? 8 : next() % 8;
                    const uint32_t buckets_skew = next() % 16 == 0 ? next() % 8 : 0;
                    const uint32_t buckets = kBuckets + buckets_skew;
                    for (uint32_t i = 0; i < nb; ++i) {
                        put(buckets + i * 8, empty);
                        const uint32_t v = next();
                        put(buckets + i * 8 + 4, v);
                    }
                    // Keys put where the table's own probing puts them, so
                    // that a lookup finds them; small ones, so that they
                    // collide, and now and then the deleted key. A key that
                    // finds no empty bucket in as many probes as there are
                    // buckets is left out.
                    const uint32_t inserts = nb * fill / 8;
                    for (uint32_t j = 0; j < inserts; ++j) {
                        uint32_t k;
                        if (next() % 6 == 0) {
                            k = deleted;
                        } else if (next() % 4 == 0) {
                            k = next();
                        } else {
                            k = next() % 64;
                        }
                        uint32_t h = jenkins(k), probes = 0;
                        for (;;) {
                            h &= nb - 1;
                            if (memory.read<uint32_t>(buckets + h * 8) == empty || probes > nb) break;
                            h += ++probes;
                        }
                        if (probes <= nb) put(buckets + h * 8, k);
                    }
                    const uint32_t ht_skew = next() % 16 == 0 ? 1 + next() % 3 : 0;
                    const uint32_t key_skew = next() % 16 == 0 ? 1 + next() % 3 : 0;
                    const uint32_t it_skew = next() % 16 == 0 ? 1 + next() % 3 : 0;
                    const uint32_t ht = kHt + ht_skew;
                    uint32_t key;
                    switch (next() % 8) {
                        case 0: case 1: case 2: case 3:
                            if (nb) {
                                const uint32_t i = next() % nb;
                                key = memory.read<uint32_t>(buckets + i * 8);
                            } else {
                                key = next();
                            }
                            break;
                        case 4: key = next() % 2 ? empty : deleted; break;
                        case 5: key = next() % 64; break;
                        default: key = next(); break;
                    }
                    const uint32_t w0 = next();
                    put(ht + 0x00, w0);
                    put(ht + 0x04, num_deleted);
                    put(ht + 0x08, use_deleted);
                    put(ht + 0x0c, deleted);
                    const uint32_t w10 = next();
                    put(ht + 0x10, w10);
                    put(ht + 0x14, empty);
                    const uint32_t w18 = next();
                    put(ht + 0x18, w18);
                    put(ht + 0x1c, buckets);
                    put(ht + 0x20, nb);
                    put(ht + 0x24, num_elements);
                    put(kKey + key_skew, key);
                    for (uint32_t j = 0; j < 8; ++j) put(kIt + j * 4, 0xDEADBEEFu);
                    for (uint32_t j = 1; j <= 24; ++j) put(kStack - j * 4, 0xDEADBEEFu);
                    const uint32_t sp = kStack - 4 * (next() % 2);
                    const uint32_t frame = (sp - 24) & ~7u;
                    // Now and then the key is one of the words the call pushes
                    // before it reads it: the guest reads what it pushed there,
                    // and the stand-in declines.
                    const bool alias = next() % 64 == 0;
                    uint32_t key_at = kKey + key_skew;
                    if (alias) key_at = frame - 24 + 4 * (next() % 2);
                    const uint32_t it = kIt + it_skew;
                    CpuState pre = probe.cpu();
                    for (uint32_t k = 3; k < 13; ++k) pre.r[k] = next();
                    for (uint32_t k = 0; k < 8; ++k) {
                        const uint32_t lo = next();
                        const uint32_t hi = next();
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
                    pre.r[0] = it;
                    pre.r[1] = ht;
                    pre.r[2] = key_at;
                    pre.sp() = sp;
                    pre.lr() = kReturnSentinel;
                    pre.pc() = entry;
                    if (num_elements == num_deleted) ++empty_tables;

                    // The guest's own three functions, which are the oracle.
                    memcpy(before.data(), memory.host(kBase), kSpan);
                    probe.cpu() = pre;
                    const uint64_t steps0 = probe.steps();
                    auto g0 = std::chrono::steady_clock::now();
                    const StopReason r = probe.call(entry, {it, ht, key_at}, kBudget);
                    const double g_ns =
                        std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - g0).count();
                    const uint64_t steps = probe.steps() - steps0;
                    const bool returned = r == StopReason::Returned;
                    const CpuState guest = probe.cpu();
                    memcpy(guest_after.data(), memory.host(kBase), kSpan);
                    const uint64_t want = digest(guest);

                    // This side's, asked exactly as a real call asks it, of
                    // the window as the guest found it.
                    memcpy(memory.host(kBase), before.data(), kSpan);
                    CpuState mine = pre;
                    ++cases;
                    auto m0 = std::chrono::steady_clock::now();
                    const uint32_t ran = ios32_standin_run(uint32_t(StandinId::DenseHashFindInt),
                                                           reinterpret_cast<Ios32Cpu*>(&mine), memory.base(),
                                                           &detail::g_mwatch_lo, &detail::g_mwatch_hi, nullptr);
                    const double m_ns =
                        std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - m0).count();
                    std::string why;
                    char line[200];
                    if (ran == IOS32_STANDIN_DECLINED) {
                        // Nothing written and nothing changed, and only where
                        // a decline is the stand-in's to make.
                        if (memcmp(&mine, &pre, sizeof mine) != 0) why += " declined, but changed a register;";
                        if (memcmp(memory.host(kBase), before.data(), kSpan) != 0) why += " declined, but wrote;";
                        if (!alias && returned && steps <= kLongWalk) why += " declined a call it should answer;";
                        if (why.empty()) {
                            if (alias) {
                                ++declined_alias;
                            } else if (!returned) {
                                ++declined_stuck;
                            } else {
                                ++declined_long;
                            }
                        }
                        if (record) fprintf(record, "hash %u declined -\n", trial);
                    } else if (ran != IOS32_STANDIN_ANSWERED) {
                        snprintf(line, sizeof line, " the stand-in faulted (%u);", ran);
                        why += line;
                    } else {
                        if (!returned) {
                            snprintf(line, sizeof line, " answered a call the guest's own copy stopped in with %s;",
                                     stopReasonName(r));
                            why += line;
                        }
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
                        if (guest.fn != mine.fn || guest.fz != mine.fz || guest.fc != mine.fc ||
                            guest.fv != mine.fv) {
                            why += " fpscr flags differ;";
                        }
                        for (uint32_t k = 0; k < 32; ++k) {
                            if (guest.d[k] == mine.d[k]) continue;
                            snprintf(line, sizeof line, " d%u differs;", k);
                            why += line;
                        }
                        const uint8_t* now = memory.host(kBase);
                        for (uint32_t off = 0; off < kSpan; off += 4) {
                            uint32_t g, m;
                            memcpy(&g, guest_after.data() + off, 4);
                            memcpy(&m, now + off, 4);
                            if (g == m) continue;
                            snprintf(line, sizeof line, " [%#x] guest %08x stand-in %08x;", kBase + off, g, m);
                            why += line;
                        }
                        if (why.empty()) {
                            guest_ns += g_ns;
                            mine_ns += m_ns;
                            guest_steps += steps;
                            uint32_t first;
                            memcpy(&first, guest_after.data() + (frame - kBase), 4);
                            if (num_elements == num_deleted) {
                                // No walk: the iterator is the end.
                            } else if (first != 0xFFFFFFFFu) {
                                ++found;
                            } else {
                                ++absent;
                            }
                        }
                        if (record) {
                            fprintf(record, "hash %u answered %016llx\n", trial, (unsigned long long)want);
                        }
                    }
                    if (!why.empty()) {
                        printf("  case %u DISAGREES (%u buckets, table %#x, key %#x at %#x, iterator %#x, sp %#x, "
                               "guest %s after %llu):%s\n",
                               trial, nb, ht, key, key_at, it, sp, stopReasonName(r), (unsigned long long)steps,
                               why.c_str());
                        return 1;
                    }
                    // The guest's window back, so the next case starts where a
                    // run of the guest's alone would have left it.
                    memcpy(memory.host(kBase), guest_after.data(), kSpan);
                    ++same;
                }
                if (record) fclose(record);
                ios32_standins_set_heap(nullptr);
                const uint64_t answered = same - declined_alias - declined_stuck - declined_long;
                const uint64_t looked = ios32_standin_bytes(uint32_t(StandinId::DenseHashFindInt)) - looked0;
                printf("  %llu cases, %llu identical: %llu answered (%llu found their key, %llu did not, %llu of an "
                       "empty table; %llu buckets looked at), %llu declined (%llu reading the words the call pushes, "
                       "%llu the guest's own copy did not return from, %llu walks too long)\n",
                       (unsigned long long)cases, (unsigned long long)same, (unsigned long long)answered,
                       (unsigned long long)found, (unsigned long long)absent, (unsigned long long)empty_tables,
                       (unsigned long long)looked,
                       (unsigned long long)(declined_alias + declined_stuck + declined_long),
                       (unsigned long long)declined_alias, (unsigned long long)declined_stuck,
                       (unsigned long long)declined_long);
                printf("    interpreted %8.2f ms (%llu guest instructions, %.1f a call), stand-in %8.2f ms, %.1fx\n",
                       guest_ns / 1e6, (unsigned long long)guest_steps,
                       answered ? (double)guest_steps / (double)answered : 0.0, mine_ns / 1e6,
                       mine_ns > 0 ? guest_ns / mine_ns : 0.0);
                return same == cases && answered ? 0 : 2;
            }

            // The bench. A table like the ones a guest keeps its objects in:
            // 8,192 buckets, 3,000 keys -- even numbers, as instance IDs are --
            // and sixteen deleted, the empty key nought and the deleted -1.
            constexpr uint32_t kBenchBuckets = 8192, kBenchKeys = 3000, kBenchDeleted = 16;
            constexpr uint32_t kRoutine = kBase + 0x38000u;
            constexpr uint32_t kNothing = kBase + 0x38080u;
            constexpr uint32_t kParams = kBase + 0x38100u;
            constexpr uint32_t kKeys = kBase + 0x40000u;
            constexpr uint32_t kMostCalls = 0x30000u / 4;
            const uint32_t calls = std::min(hashbench_calls, kMostCalls);
            for (uint32_t i = 0; i < kBenchBuckets; ++i) {
                put(kBuckets + i * 8, 0);
                put(kBuckets + i * 8 + 4, 0);
            }
            std::vector<uint32_t> keys;
            std::set<uint32_t> in_table;
            auto insert = [&](uint32_t key, uint32_t value) {
                uint32_t h = jenkins(key), probes = 0;
                for (;;) {
                    h &= kBenchBuckets - 1;
                    if (memory.read<uint32_t>(kBuckets + h * 8) == 0) break;
                    h += ++probes;
                }
                put(kBuckets + h * 8, key);
                put(kBuckets + h * 8 + 4, value);
                return h;
            };
            while (keys.size() < kBenchKeys + kBenchDeleted) {
                const uint32_t key = (next() % 0x100000u) * 2 + 2;
                if (!in_table.insert(key).second) continue;
                const uint32_t h = insert(key, kBase + 0x50000u + static_cast<uint32_t>(keys.size()) * 16);
                if (keys.size() >= kBenchKeys) put(kBuckets + h * 8, 0xFFFFFFFFu);  // deleted
                keys.push_back(key);
            }
            keys.resize(kBenchKeys);
            put(kHt + 0x00, 0);
            put(kHt + 0x04, kBenchDeleted);
            put(kHt + 0x08, 1);
            put(kHt + 0x0c, 0xFFFFFFFFu);
            put(kHt + 0x10, 0);
            put(kHt + 0x14, 0);
            put(kHt + 0x18, 0);
            put(kHt + 0x1c, kBuckets);
            put(kHt + 0x20, kBenchBuckets);
            put(kHt + 0x24, kBenchKeys + kBenchDeleted);
            // The routine: count lookups of the keys in turn, through a
            // register, each adding the iterator's bucket to a sum.
            //   params: +0 count, +4 the keys, +8 the table, +12 the function,
            //           +16 the iterator, +28 the sum
            const uint32_t routine[] = {
                0xe92d40f0,  // push {r4-r7, lr}
                0xe1a04000,  // mov r4, r0
                0xe5945000,  // ldr r5, [r4]
                0xe5946004,  // ldr r6, [r4, #4]
                0xe2840010,  // loop: add r0, r4, #16
                0xe5941008,  // ldr r1, [r4, #8]
                0xe1a02006,  // mov r2, r6
                0xe594700c,  // ldr r7, [r4, #12]
                0xe12fff37,  // blx r7
                0xe5940014,  // ldr r0, [r4, #20]
                0xe594101c,  // ldr r1, [r4, #28]
                0xe0811000,  // add r1, r1, r0
                0xe584101c,  // str r1, [r4, #28]
                0xe2866004,  // add r6, r6, #4
                0xe2555001,  // subs r5, r5, #1
                0x1afffff3,  // bne loop
                0xe8bd80f0,  // pop {r4-r7, pc}
            };
            for (uint32_t k = 0; k < sizeof routine / 4; ++k) put(kRoutine + k * 4, routine[k]);
            put(kNothing, 0xe12fff1e);  // bx lr
            // Lowered where the guest arrives, as a copy of code outside an
            // image is.
            noteCodeCopiedOutOfAnImage(kRoutine, sizeof routine);
            noteCodeCopiedOutOfAnImage(kNothing, 4);
            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
            probe.addStandin(entry, StandinId::DenseHashFindInt);
            printf("  stand-ins %s; %u keys in %u buckets, %u deleted\n",
                   ios32_standins_enabled() ? "on" : "off (IOS32_NO_STANDINS)", kBenchKeys, kBenchBuckets,
                   kBenchDeleted);
            for (int absent = 0; absent < 2; ++absent) {
                for (uint32_t i = 0; i < calls; ++i) {
                    uint32_t key = keys[next() % kBenchKeys];
                    if (absent) {
                        do {
                            key = (next() % 0x100000u) * 2 + 2;
                        } while (in_table.count(key));
                    }
                    put(kKeys + i * 4, key);
                }
                double through[2] = {0, 0};
                uint64_t steps_of[2] = {0, 0};
                uint32_t sum = 0;
                const uint64_t answered0 = ios32_standin_calls(uint32_t(StandinId::DenseHashFindInt));
                const uint64_t looked0 = ios32_standin_bytes(uint32_t(StandinId::DenseHashFindInt));
                // The routine calling find, and calling a function that only
                // returns; the least of three runs each.
                for (int nothing = 0; nothing < 2; ++nothing) {
                    double best = 0;
                    for (int run = 0; run < 3; ++run) {
                        put(kParams + 0, calls);
                        put(kParams + 4, kKeys);
                        put(kParams + 8, kHt);
                        put(kParams + 12, nothing ? kNothing : entry);
                        put(kParams + 28, 0);
                        probe.cpu().sp() = kStack;
                        const uint64_t s0 = probe.steps();
                        auto t0 = std::chrono::steady_clock::now();
                        const StopReason r = probe.callPointer(kRoutine, {kParams}, 1ull << 40);
                        const double ns =
                            std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count();
                        if (r != StopReason::Returned) {
                            printf("  the routine stopped with %s at %#x\n", stopReasonName(r), probe.stopPc());
                            return 1;
                        }
                        if (run == 0 || ns < best) best = ns;
                        steps_of[nothing] = probe.steps() - s0;
                        if (!nothing) sum = memory.read<uint32_t>(kParams + 28);
                    }
                    through[nothing] = best;
                }
                const uint64_t answered = ios32_standin_calls(uint32_t(StandinId::DenseHashFindInt)) - answered0;
                const uint64_t looked = ios32_standin_bytes(uint32_t(StandinId::DenseHashFindInt)) - looked0;
                // And find asked from the host, a call at a time.
                const uint32_t host_calls = std::min<uint32_t>(calls, 5000);
                const uint64_t h0 = probe.steps();
                auto t0 = std::chrono::steady_clock::now();
                for (uint32_t i = 0; i < host_calls; ++i) {
                    probe.cpu().sp() = kStack;
                    const StopReason r = probe.call(entry, {kIt, kHt, kKeys + i * 4}, 1ull << 30);
                    if (r != StopReason::Returned) {
                        printf("  find stopped with %s\n", stopReasonName(r));
                        return 1;
                    }
                }
                const double host_ns =
                    std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count();
                const uint64_t host_steps = probe.steps() - h0;
                printf("  %s: %u lookups from a routine of the guest's, %.0f ns a lookup, %.1f guest instructions "
                       "a lookup (the routine's own %.1f); %llu answered by the stand-in, %.2f buckets each; sum "
                       "%08x\n",
                       absent ? "keys not in the table" : "keys in the table", calls, through[0] / calls,
                       (double)steps_of[0] / calls, (double)steps_of[1] / calls,
                       (unsigned long long)answered, answered ? (double)looked / (double)answered : 0.0, sum);
                printf("    from the host: %.0f ns a call, %.1f guest instructions a call\n", host_ns / host_calls,
                       (double)host_steps / host_calls);
            }
            ios32_standins_set_heap(nullptr);
            return 0;
        }
