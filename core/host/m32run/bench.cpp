// Part of core/host/m32run.cpp: main's benchmarks: --benchcall, --benchimport, --bench-mix and the rest.
        if (!benchcalls.empty() || !benchimports.empty() || do_benchmix ||
            !neonregs.empty() ||
            !benchjit.empty() || do_jitdiff) {
            hdr("bench");
            const uint32_t scratch = kMixScratch;
            const uint32_t scratch_size = kMixScratchSize;
            std::string berr;
            if (!memory.mapRange(scratch, scratch_size, kProtRead | kProtWrite, &berr) ||
                !memory.commit(&berr)) {
                fprintf(stderr, "error: %s\n", berr.c_str());
                return 1;
            }
            // Two reads of the clock straddle every bridge call below, and a
            // read is not free next to a call that costs a few hundred
            // nanoseconds. Measured rather than assumed, and subtracted.
            auto clk0 = std::chrono::steady_clock::now();
            for (int i = 0; i < 200000; ++i) {
                auto a = std::chrono::steady_clock::now();
                auto b = std::chrono::steady_clock::now();
                (void)(b - a);
            }
            const double clock_ns =
                std::chrono::duration<double, std::nano>(
                    std::chrono::steady_clock::now() - clk0).count() /
                200000.0;
            printf("  clock overhead %.1f ns per timed pair\n", clock_ns);
            // FN:N:A0,A1,... -- a call's arguments, in r0 on; the scratch
            // block's address in r0 where none are given. The functions a
            // phone's game spends its NEON in take pointers to their buffers
            // and a stride, and nought for each is a fault.
            auto argsOf = [&](const std::string& spec) {
                std::vector<uint32_t> args{scratch};
                const size_t colon = spec.find(':');
                const size_t second = colon == std::string::npos ? colon : spec.find(':', colon + 1);
                if (second == std::string::npos) return args;
                args.clear();
                for (const char* q = spec.c_str() + second + 1; *q;) {
                    char* end = nullptr;
                    args.push_back(uint32_t(strtoul(q, &end, 0)));
                    if (end == q) break;
                    q = *end == ',' ? end + 1 : end;
                }
                return args;
            };

            for (const std::string& spec : benchcalls) {
                size_t colon = spec.find(':');
                uint32_t fn = strtoul(spec.substr(0, colon).c_str(), nullptr, 0);
                uint64_t iters = colon == std::string::npos
                                     ? 100
                                     : strtoull(spec.c_str() + colon + 1, nullptr, 0);
                const std::vector<uint32_t> args = argsOf(spec);
                Interpreter probe(img, memory, loader);
                // The interpreter is what is under test. A host linked with
                // RECOMPILER=1 would otherwise measure the generated C, and the
                // whole point of this exercise is the engine that runs the
                // apps no recompiler can be built for. --bench-recompiler is the
                // deliberate exception; see above.
                probe.setUseRecompiler(bench_recompiler);
                probe.setRecompilerInner(bench_recompiler);
                // The histogram is off in the loop it is meant to measure, so
                // the timing is the engine's own. Every iteration of this
                // benchmark runs the identical instruction sequence -- the
                // counts divide exactly -- so the first one is the whole mix.
                probe.setOpCounts(true);
                memset(memory.host(scratch), 0, scratch_size);
                std::map<std::string, uint64_t> traps;
                uint64_t ndispatch = 0;
                double bridge_ns = 0;
                StopReason r = StopReason::Returned;
                auto t0 = std::chrono::steady_clock::now();
                for (uint64_t it = 0; it < iters; ++it) {
                    if (it == 1) probe.setOpCounts(false);
                    probe.cpu().sp() = scratch + scratch_size - 4096;
                    r = probe.call(fn, args, budget);
                    while (r == StopReason::ImportTrap) {
                        uint32_t idx = probe.stopImport();
                        traps[idx < loader.imports().size()
                                  ? loader.imports()[idx].symbol
                                  : "?"]++;
                        auto b0 = std::chrono::steady_clock::now();
                        BridgeResult br = bridge.dispatch(probe, idx);
                        bridge_ns += std::chrono::duration<double, std::nano>(
                                         std::chrono::steady_clock::now() - b0)
                                         .count();
                        ++ndispatch;
                        if (!br.handled) break;
                        r = probe.run(budget);
                    }
                    if (r != StopReason::Returned) break;
                }
                const double total_ns =
                    std::chrono::duration<double, std::nano>(
                        std::chrono::steady_clock::now() - t0).count();
                bridge_ns -= ndispatch * clock_ns;
                const uint64_t steps = probe.steps();
                printf("  %#x x%llu -> %-16s %llu instructions, %llu bridge calls\n", fn,
                       (unsigned long long)iters, stopReasonName(r),
                       (unsigned long long)steps, (unsigned long long)ndispatch);
                printf("    %.1f ms total, %.1f%% bridge (%.0f ns/call), "
                       "%.1f M instructions/s over the rest\n",
                       total_ns / 1e6, 100.0 * bridge_ns / total_ns,
                       ndispatch ? bridge_ns / ndispatch : 0.0,
                       steps / ((total_ns - bridge_ns) / 1e3));
                if (!traps.empty()) {
                    std::vector<std::pair<uint64_t, std::string>> by_count;
                    for (const auto& [s, n] : traps) by_count.push_back({n, s});
                    std::sort(by_count.rbegin(), by_count.rend());
                    // Named for what they are rather than for what a trap is:
                    // the interpreter answers the SjLj pair inside its own loop
                    // now and those never reach dispatch, so this census counts
                    // the traps that came through the bridge and not every trap
                    // the guest took. IOS32_SYMHIST counts both -- see
                    // Interpreter::fastImport, which writes into the same array.
                    printf("    bridge traps:");
                    for (size_t i = 0; i < by_count.size() && i < 6; ++i)
                        printf(" %s x%llu", by_count[i].second.c_str(),
                               (unsigned long long)by_count[i].first);
                    printf("\n");
                }
                // Which opcodes the guest actually runs, by dynamic count --
                // the only list worth optimising against.
                std::vector<std::pair<uint64_t, const char*>> ops;
                uint64_t counted = 0;
                for (size_t i = 0; i < probe.opCounts().size(); ++i)
                    if (probe.opCounts()[i]) {
                        ops.push_back({probe.opCounts()[i], irOpName((uint16_t)i)});
                        counted += probe.opCounts()[i];
                    }
                std::sort(ops.rbegin(), ops.rend());
                printf("    ops:");
                // Against the counted iteration, not the whole run: the counter
                // was on for one pass and the shares are the same either way.
                for (size_t i = 0; i < ops.size() && i < 12; ++i)
                    printf(" %s %.1f%%", ops[i].second,
                           100.0 * ops[i].first / (counted ? counted : 1));
                printf("\n");
                // And which followed which, when IOS32_PAIRS asked. This is
                // the list a superinstruction is chosen from: a pair fused
                // into one record trades two dispatches for one, and the
                // share here is the share of dispatches it would remove.
                if (!probe.pairCounts().empty()) {
                    std::vector<std::pair<uint64_t, size_t>> pairs;
                    uint64_t npairs = 0;
                    for (size_t i = 0; i < probe.pairCounts().size(); ++i)
                        if (probe.pairCounts()[i]) {
                            pairs.push_back({probe.pairCounts()[i], i});
                            npairs += probe.pairCounts()[i];
                        }
                    std::sort(pairs.rbegin(), pairs.rend());
                    printf("    adjacent pairs (%llu counted):\n",
                           (unsigned long long)npairs);
                    for (size_t i = 0; i < pairs.size() && i < 14; ++i) {
                        const size_t a = pairs[i].second / OP_COUNT;
                        const size_t b = pairs[i].second % OP_COUNT;
                        printf("      %5.2f%%  %-14s -> %s\n",
                               100.0 * pairs[i].first / (npairs ? npairs : 1),
                               irOpName((uint16_t)a), irOpName((uint16_t)b));
                    }
                }
            }

            // ----------------------------------------------- the JIT spike
            // What a runtime code generator over this IR would be worth,
            // measured against the two engines that already exist rather than
            // argued for. Off unless asked for and wired nowhere else; whether
            // a phone will permit any of it is core/host/jit_probe.c's
            // question, and this one is worth answering either way.
            if (!benchjit.empty() || do_jitdiff || !neonregs.empty()) {
                // A zeroed argument makes a transform transform zeros, which
                // every engine agrees on for the wrong reason. Seeding
                // the coefficient block is the difference between a
                // differential test and a formality. Only the low kilobyte,
                // because the guest stack lives at the top of this region.
                auto reset = [&](bool doseed) {
                    memset(memory.host(scratch), 0, scratch_size);
                    if (!doseed) return;
                    uint32_t x = 0x12345678u;
                    for (uint32_t i = 0; i < 0x400; i += 4) {
                        x = x * 1664525u + 1013904223u;
                        memory.write<uint32_t>(scratch + i, x);
                    }
                };

                struct End {
                    int stop = -1;
                    uint32_t r[15] = {};
                    uint8_t f[4] = {};
                    uint64_t d[32] = {};
                    uint64_t hash = 0;
                    uint64_t steps = 0;
                    double ns = 0;
                    // FPSCR whole, its four flags included. Beside the
                    // comparison rather than in it: the engines the
                    // differentials compare do not all keep it.
                    uint32_t fpscr = 0;
                    bool operator==(const End& o) const {
                        return stop == o.stop && hash == o.hash &&
                               !memcmp(r, o.r, sizeof r) &&
                               !memcmp(f, o.f, sizeof f) &&
                               !memcmp(d, o.d, sizeof d);
                    }
                };
                // 0 = interpreter, 1 = the generated C, 2 = the JIT.
                // `traps` decides whether an import is serviced or is simply
                // where the comparison stops. The sweep below leaves it off:
                // calling an arbitrary guest function with a zeroed argument
                // hands the bridge pointers that are not objects, and the
                // ninetieth function it tried took the process down inside
                // -[NSBundle pathForResource:ofType:]. Two engines arriving at
                // the same trap with the same registers is the differential;
                // what the bridge would have done next is not.
                // The JIT is engine 2 where there is one (IOS32_JIT, which is
                // build/m32run-jit). Engine 4 is the JIT of --frozen, in the
                // instantiation --mutate can spoil. The binary without a JIT
                // has engines 0 and 1 and no caller that asks for another.
                // A JIT is not called: it is made for the interpreter, whose
                // plain slices then run in it, and every engine is entered by
                // Interpreter::call and gone on with by Interpreter::run.
#if IOS32_JIT
                using BlockStats = Jit::Stats;
                // What the JIT of the last run by a JIT held beside its code.
                Jit::Holding held;
#else
                struct BlockStats {};
#endif
                // What a call is handed: --bench-jit's FN:N:A0,... sets it.
                std::vector<uint32_t> call_args{scratch};
                auto run = [&](int engine, uint32_t fn, uint64_t iters,
                               bool doseed, BlockStats* out,
                               bool traps = true) -> End {
                    Interpreter probe(img, memory, loader);
                    probe.setUseRecompiler(engine == 1);
                    probe.setRecompilerInner(engine == 1);
#if IOS32_JIT
                    // Whatever IOS32_ENGINE gave the run, an engine here is the one it is
                    // called: the interpreter is the interpreter, and a JIT is the one
                    // made for the probe below.
                    probe.setJit(0);
                    std::unique_ptr<Jit> jit;
                    if (engine == 2) jit.reset(new Jit(probe));
                    if (engine == 4) jit.reset(new Jit(probe, jitdiff_mutate));
#endif
                    auto call = [&]() {
                        return probe.call(fn, call_args, budget);
                    };
                    auto resume = [&]() {
                        return probe.run(budget);
                    };
                    auto once = [&]() {
                        probe.cpu().sp() = scratch + scratch_size - 4096;
                        StopReason r = call();
                        while (traps && r == StopReason::ImportTrap) {
                            BridgeResult br = bridge.dispatch(probe, probe.stopImport());
                            if (!br.handled) break;
                            r = resume();
                        }
                        return r;
                    };
                    End e;
                    reset(doseed);
                    // One call before the clock starts, so the JIT is timed
                    // running rather than compiling; emission is reported on
                    // its own below.
                    e.stop = (int)once();
#if IOS32_JIT
                    // Only where calls are then timed: with none, the one call
                    // is the run, and its counters are what --jit-diff compares.
                    if (jit && iters) jit->resetRunStats();
#endif
                    const uint64_t warm_steps = probe.steps();
                    auto t0 = std::chrono::steady_clock::now();
                    for (uint64_t it = 0; it < iters; ++it) {
                        if ((int)once() != e.stop) break;
                    }
                    e.ns = std::chrono::duration<double, std::nano>(
                               std::chrono::steady_clock::now() - t0).count();
                    // Guest instructions in a *timed* call, not in the warm-up
                    // one. The scratch is seeded once, so the first call
                    // transforms a block of pseudo-random coefficients and the
                    // ones after it transform the result -- 1491 instructions
                    // against 836. Pricing the timed calls with the warm-up's
                    // count overstates every engine by the same 1.8x, which is
                    // invisible in the ratios and wrong in the throughput.
                    e.steps = iters ? (probe.steps() - warm_steps) / iters
                                    : warm_steps;
                    memcpy(e.r, probe.cpu().r, sizeof e.r);
                    e.f[0] = probe.cpu().n; e.f[1] = probe.cpu().z;
                    e.f[2] = probe.cpu().c; e.f[3] = probe.cpu().v;
                    memcpy(e.d, probe.cpu().d, sizeof e.d);
                    e.fpscr = probe.cpu().fpscrValue();
                    uint64_t h = 1469598103934665603ull;
                    const uint8_t* p = memory.host(scratch);
                    for (uint32_t i = 0; i < scratch_size; ++i)
                        h = (h ^ p[i]) * 1099511628211ull;
                    e.hash = h;
#if IOS32_JIT
                    if (out && jit) *out = jit->stats();
                    if (jit) held = jit->holding();
#else
                    (void)out;
#endif
                    return e;
                };

#if IOS32_JIT
                {
                    Interpreter probe(img, memory, loader);
                    Jit probe_jit(probe);
                    printf("  jit code buffer: %s%s\n",
                           probe_jit.available() ? probe_jit.mapping() : "unavailable: ",
                           probe_jit.available() ? "" : probe_jit.whyNot());
                    // What the emitter covers, against the image rather than
                    // against the one function being benchmarked.
                    int ops = 0;
                    for (uint16_t o = 0; o < OP_COUNT; ++o)
                        if (Jit::implemented(o)) ++ops;
                    uint64_t covered = 0, present = 0;
                    std::map<uint16_t, uint64_t> seen;
                    for (uint32_t i = 0; i < img.header().n_code; ++i) {
                        const uint16_t o = img.code()[i].op;
                        seen[o]++;
                        ++present;
                        if (Jit::implemented(o)) ++covered;
                    }
                    printf("  emitter covers %d opcodes of %d, %.1f%% of the "
                           "%llu instructions in the image (%zu opcodes appear)\n",
                           ops, (int)OP_COUNT, 100.0 * covered / present,
                           (unsigned long long)present, seen.size());
                }

                for (const std::string& spec : benchjit) {
                    size_t colon = spec.find(':');
                    uint32_t fn = strtoul(spec.substr(0, colon).c_str(), nullptr, 0);
                    uint64_t iters =
                        colon == std::string::npos
                            ? 100
                            : strtoull(spec.c_str() + colon + 1, nullptr, 0);
                    call_args = argsOf(spec);
                    Jit::Stats js;
                    // The interpreter's calls twice before the JIT's. The
                    // engines run one after another over the image's own
                    // data, which nothing puts back between them, so a
                    // function that leaves something there -- a count of its
                    // calls in a global -- is not the same function the second
                    // time, by any engine: its registers or the 64 KB compared
                    // say how many calls came before. Two runs of the
                    // interpreter that differ say so, and the JIT is held to
                    // what the two agree on, as --jit-slices counts such a
                    // function apart (probe_jitslices.cpp). Putting the data
                    // back between engines is not exact: a call's imports
                    // leave what they leave in the guest's heap and the
                    // bridge, which no copy of the image's data has.
                    const End ei = run(0, fn, iters, true, nullptr);
                    const End ei2 = run(0, fn, iters, true, nullptr);
                    const End ec = run(1, fn, iters, true, nullptr);
                    const End ej = run(2, fn, iters, true, &js);
                    const bool have_c = recompilerFunctionCount() != 0;
                    const double per_i = ei.ns / iters, per_c = ec.ns / iters,
                                 per_j = ej.ns / iters;
                    printf("  %#x x%llu, %llu guest instructions a call\n", fn,
                           (unsigned long long)iters,
                           (unsigned long long)ei.steps);
                    (void)ec;
                    printf("    %-18s %9s %9s %16s %13s %8s\n", "engine", "ms",
                           "us/call", "M instructions/s", "x interpreter", "x of C");
                    auto row = [&](const char* name, double per, bool valid) {
                        if (!valid) { printf("    %-18s %9s\n", name, "n/a"); return; }
                        printf("    %-18s %9.2f %9.3f %16.1f %13.2f %7.1f%%\n", name,
                               per * iters / 1e6, per / 1e3,
                               ei.steps * 1e3 / per,
                               per_i / per,
                               have_c ? 100.0 * per_c / per : 0.0);
                    };
                    row("interpreter", per_i, true);
                    row("recompiled C", per_c, have_c);
                    row("JIT", per_j, true);

                    // The three-way differential. Anything the JIT got wrong
                    // that the other two agree on shows here and nowhere else.
                    // Of what the interpreter's two runs agree on: a function
                    // that is the same twice is compared whole, as it was.
                    const auto agree = [&](const End& a, const End& b) {
                        for (int r = 0; r < 15; ++r)
                            if (ei.r[r] == ei2.r[r] && a.r[r] != b.r[r]) return false;
                        for (int r = 0; r < 32; ++r)
                            if (ei.d[r] == ei2.d[r] && a.d[r] != b.d[r]) return false;
                        return (memcmp(ei.f, ei2.f, 4) || !memcmp(a.f, b.f, 4)) &&
                               (ei.hash != ei2.hash || a.hash == b.hash) &&
                               (ei.stop != ei2.stop || a.stop == b.stop);
                    };
                    const bool reproducible = ei == ei2;
                    if (!reproducible) {
                        // Where the two runs differ, in their words.
                        std::string where;
                        char part[96];
                        const auto add = [&](const char* text) { where += where.empty() ? " in " : ", "; where += text; };
                        for (int r = 0; r < 15; ++r)
                            if (ei.r[r] != ei2.r[r]) {
                                snprintf(part, sizeof part, "r%d %#x then %#x", r, ei.r[r], ei2.r[r]);
                                add(part);
                            }
                        for (int r = 0; r < 32; ++r)
                            if (ei.d[r] != ei2.d[r]) {
                                snprintf(part, sizeof part, "d%d %#llx then %#llx", r, (unsigned long long)ei.d[r],
                                         (unsigned long long)ei2.d[r]);
                                add(part);
                            }
                        if (memcmp(ei.f, ei2.f, 4)) {
                            snprintf(part, sizeof part, "nzcv %d%d%d%d then %d%d%d%d", ei.f[0], ei.f[1], ei.f[2],
                                     ei.f[3], ei2.f[0], ei2.f[1], ei2.f[2], ei2.f[3]);
                            add(part);
                        }
                        if (ei.hash != ei2.hash) add("the guest memory compared");
                        if (ei.stop != ei2.stop) {
                            snprintf(part, sizeof part, "the stop %s then %s", stopReasonName((StopReason)ei.stop),
                                     stopReasonName((StopReason)ei2.stop));
                            add(part);
                        }
                        // Why, where the list --jit-slices reads says: one
                        // that reads the clock leaves nothing behind it.
                        printf("    differential: not reproducible: two runs of the interpreter differ,%s; %s\n",
                               where.c_str(),
                               jitslices::knownToDiffer(fn) ? "it is one of those known to (below)"
                                                            : "it leaves something in the guest's own data");
                    }
                    printf("    differential: %sinterpreter %s JIT", reproducible ? "" : "on the rest, ",
                           agree(ei, ej) ? "==" : "\033[31m!=\033[0m");
                    if (have_c)
                        printf(", interpreter %s recompiled C",
                               agree(ei, ec) ? "==" : "\033[31m!=\033[0m");
                    printf("  (r0-r14, NZCV, d0-d31, %u KB of guest memory%s)\n",
                           scratch_size >> 10, reproducible ? "" : ", where the interpreter's two runs agree");
                    if (!agree(ei, ej)) {
                        for (int r = 0; r < 15; ++r)
                            if (ei.r[r] == ei2.r[r] && ei.r[r] != ej.r[r])
                                printf("      r%-2d interpreter %#010x  jit %#010x\n", r,
                                       ei.r[r], ej.r[r]);
                        for (int r = 0; r < 32; ++r)
                            if (ei.d[r] == ei2.d[r] && ei.d[r] != ej.d[r])
                                printf("      d%-2d interpreter %#018llx  jit %#018llx\n", r,
                                       (unsigned long long)ei.d[r],
                                       (unsigned long long)ej.d[r]);
                        if (!memcmp(ei.f, ei2.f, 4) && memcmp(ei.f, ej.f, 4))
                            printf("      nzcv interpreter %d%d%d%d  jit %d%d%d%d\n",
                                   ei.f[0], ei.f[1], ei.f[2], ei.f[3],
                                   ej.f[0], ej.f[1], ej.f[2], ej.f[3]);
                        if (ei.hash == ei2.hash && ei.hash != ej.hash) printf("      guest memory differs\n");
                        if (ei.stop == ei2.stop && ei.stop != ej.stop)
                            printf("      stop interpreter %s  jit %s\n",
                                   stopReasonName((StopReason)ei.stop),
                                   stopReasonName((StopReason)ej.stop));
                    }
                    // A function two runs of one engine differ on is on the
                    // list --jit-slices reads, with why.
                    if (!reproducible || !agree(ei, ej))
                        if (const char* why = jitslices::knownToDiffer(fn))
                            printf("      known: two runs of one engine differ here, because %s\n", why);
                    printf("    compiled %llu blocks, %llu guest instructions -> "
                           "%llu host (%.2fx), %.0f us to emit (%.1f ns/record)\n",
                           (unsigned long long)js.blocks,
                           (unsigned long long)js.records,
                           (unsigned long long)js.words,
                           js.records ? (double)js.words / js.records : 0.0,
                           js.emit_ns / 1e3,
                           js.records ? (double)js.emit_ns / js.records : 0.0);
                    // What the timed calls did, by the counts every JIT keeps
                    // -- a session's too, which is what makes these the
                    // numbers a phone's log has: each interpreter counts in
                    // its own state, and the probe has handed its in.
                    printf("    %llu block entries a call, %llu instructions "
                           "interpreted (%.2f%%)\n",
                           (unsigned long long)(js.entered / iters),
                           (unsigned long long)(js.walked / iters),
                           ei.steps ? 100.0 * (js.walked / (double)iters) /
                                          ei.steps
                                    : 0.0);
                    const auto a_call = [iters](uint64_t n) { return double(n) / double(iters); };
                    if (js.entered) {
                        // The blocks the loop came to, by an arrival or by
                        // the line going on, and those it did not: a turn
                        // inside a block, and a block entered from another
                        // by a link.
                        printf("    a call enters %.1f blocks, %.1f arrived at, %.1f fallen into, %.1f a turn "
                               "inside a block and %.1f from another block by a link, %.1f instructions a block; "
                               "and walks %.1f times, %.1f of them from an arrival\n",
                               a_call(js.entered),
                               a_call(js.entered - js.fallen_into - js.turns - js.linked - js.probed),
                               a_call(js.fallen_into), a_call(js.turns), a_call(js.linked),
                               double(js.in_blocks) / double(js.entered), a_call(js.walks),
                               a_call(js.walks_arrived));
                        // And what the table of arrivals did: the blocks
                        // entered from another's way out by a register, the
                        // arrivals of the loop's it answered, and the ways
                        // out that asked it and came back to the loop.
                        printf("    ...%.1f more from another block's way out by a register, by the table of "
                               "arrivals, which answered %.1f of the arrivals; %.1f ways out by a register found no "
                               "block there\n",
                               a_call(js.probed), a_call(js.tabled), a_call(js.probes_missed));
                    }
                    if (js.walked) {
                        printf("    interpreted a call, by why:");
                        const double ran = double(js.in_blocks + js.walked);
                        const char* sep = "";
                        for (size_t k = 0; k < IOS32_TALLY_WALKED; ++k) {
                            if (!js.walked_by[k]) continue;
                            printf("%s %.1f for %s (%.1f%%)", sep, a_call(js.walked_by[k]),
                                   Jit::walkedCause(k).c_str(), 100.0 * double(js.walked_by[k]) / ran);
                            sep = ",";
                        }
                        printf("\n");
                    }
                    printf("    a call asks the host about %.1f arrivals, has %.1f imports answered without "
                           "leaving the loop and stops at an import %.1f times, in %.1f slices\n",
                           a_call(js.host_arrivals), a_call(js.imports_answered), a_call(js.import_stops),
                           a_call(js.slices));
                    // Where the host instructions go, weighted by how often
                    // each block ran: every entry runs the block's words from
                    // where its two entries meet to its way back to the loop,
                    // an entry by the loop its entry and the way back too, and
                    // an entry by a link the way in by a link. The loads and
                    // stores are the guest's registers', which only the loop's
                    // entry and the way back to it make: blocks that go on
                    // into each other keep them in the host's.
                    if (js.run_records) {
                        printf("    a call runs %llu host instructions for %llu "
                               "guest (%.2fx); %llu load and %llu store the "
                               "guest's registers on the way from the loop and "
                               "back, %.1f%% of the host stream\n",
                               (unsigned long long)(js.run_words / iters),
                               (unsigned long long)(js.run_records / iters),
                               (double)js.run_words / js.run_records,
                               (unsigned long long)(js.run_loads / iters),
                               (unsigned long long)(js.run_stores / iters),
                               100.0 * (js.run_loads + js.run_stores) /
                                   js.run_words);
                    }
                    std::vector<std::pair<uint64_t, const char*>> ref;
                    for (uint16_t o = 0; o < OP_COUNT; ++o)
                        if (js.refused[o]) ref.push_back({js.refused[o], irOpName(o)});
                    std::sort(ref.rbegin(), ref.rend());
                    if (!ref.empty()) {
                        printf("    blocks ended by a form the emitter declined:");
                        for (size_t i = 0; i < ref.size() && i < 10; ++i)
                            printf(" %s x%llu", ref[i].second,
                                   (unsigned long long)ref[i].first);
                        printf("\n");
                    }
                    // And what its JIT held of the process's memory beside
                    // its code, by part, as a session's says it when it ends.
                    if (const std::string said = Jit::heldSaid(held); !said.empty())
                        printf("    %s\n", said.c_str() + 2);

                }
                call_args = {scratch};

#endif  // IOS32_JIT

                // One call, no seeding and no repeat: the function under test
                // loads its own register file, and a second call would only
                // run the same instructions over their own results.
                for (uint32_t fn : neonregs) {
                    const End end = run(0, fn, 0, false, nullptr);
                    printf("  neon-regs %#x interpreted %s", fn,
                           end.stop == (int)StopReason::Returned ? "returned" : "STOPPED");
                    for (int r = 0; r < 32; ++r) printf(" %016llx", (unsigned long long)end.d[r]);
                    printf("\n");
                }

#if IOS32_JIT
                // --jit-threads: one JIT of the session's, by several threads.
                if (jitthreads)
                    return jitthreads::run(img, memory, loader, bridge, jitthreads, jitslices_n, jitslices_seed,
                                           jitthreads_count, budget);
                // --jit-slices: the interpreter and the JIT a slice at a time.
                if (jitslices_n)
                    return jitslices::run(img, memory, loader, bridge, jitslices_n, jitslices_seed,
                                          jitslices_scope, jitslices_one, budget, jitdiff_mutate);
                if (do_jitdiff) {
                    // The benchmarked function reaches 25 opcodes. Everything
                    // else the image contains reaches the rest, and an emitter
                    // bug in one of those is invisible until something runs
                    // it -- so the sweep is over the whole function table
                    // rather than over the profile's few dozen.
                    //
                    // Most guest functions cannot be called from here at all:
                    // they get a zeroed scratch struct where the app would
                    // have handed them an object graph, so they fault, or trap
                    // on an import, or never terminate. That is fine. What
                    // matters is that the three engines do the same thing,
                    // whatever it is -- a fault at the same address after the
                    // same number of instructions is as good a differential as
                    // a return value. Only functions the interpreter cannot
                    // reproduce twice in a row are dropped, and they are
                    // dropped because a function that moves guest globals says
                    // nothing about an engine when it is run again.
                    // --frozen: the JIT over the same functions, each run
                    // once, and everything two JITs were held to each other
                    // in as a digest a function -- the stop, the registers,
                    // the flags, d0-d31, memory, what was interpreted and
                    // every counter but the clock's -- a line every `per`
                    // functions (core/host/frozen.h, tests/frozen/jit.txt).
                    // The image is named by its SHA-256. No interpreter runs
                    // beside it there: a function is run once by one engine,
                    // and what it left behind it is the history the record
                    // was made with.
                    if (jitdiff_frozen.given) {
                        if (jitdiff_scope == 0) {
                            fprintf(stderr, "m32run-jit: --frozen goes with --jit-diff mix or --jit-diff all\n");
                            return 2;
                        }
                        frozen::Chunk chunk;
                        chunk.list = jitdiff_frozen.list;
                        const std::string prefix = "jit/runs/" + frozen::sha256(argv[1]) + "/";
                        uint64_t ran = 0, tampered = 0;
                        std::map<int, int> stops;
                        auto frozenSweep = [&](const uint32_t* addrs, size_t n, const char* what, size_t per) {
                            for (size_t i = 0; i < n; ++i) {
                                if (i % per == 0) {
                                    char nth[16];
                                    snprintf(nth, sizeof nth, "/%03zu", i / per);
                                    chunk.begin(prefix + what + nth, false);
                                }
                                Jit::Stats s;
                                End e = run(4, addrs[i], 0, false, &s, false);
                                if (jitdiff_tamper && ran % 7 == 3) {
                                    if (jitdiff_tamper == 1) e.r[4] ^= 0x100;
                                    if (jitdiff_tamper == 2) e.hash ^= 1;
                                    if (jitdiff_tamper == 3) ++s.entries;
                                    ++tampered;
                                }
                                ++ran;
                                stops[e.stop]++;
                                uint64_t h = frozen::kSeed;
                                h = frozen::fnvOf(h, e.stop);
                                h = frozen::fnv(h, e.r, sizeof e.r);
                                h = frozen::fnv(h, e.f, sizeof e.f);
                                h = frozen::fnv(h, e.d, sizeof e.d);
                                h = frozen::fnvOf(h, e.hash);
                                h = frozen::fnvOf(h, e.steps);
                                for (uint64_t v : {s.blocks, s.records, s.words, s.loads, s.stores, s.entries,
                                                   s.interpreted, s.run_words, s.run_loads, s.run_stores,
                                                   s.run_records, s.code_bytes})
                                    h = frozen::fnvOf(h, v);
                                // Each opcode's refusals: the opcodes there were when the
                                // record was made, and one appended since only where it was
                                // refused, so that an opcode appended moves no function's line
                                // where nothing refused it (probe_jitdiff.cpp, Totals::declined).
                                constexpr size_t kOpcodesOfTheRecord = 285;
                                h = frozen::fnv(h, s.refused, sizeof(uint64_t) * kOpcodesOfTheRecord);
                                for (size_t o = kOpcodesOfTheRecord; o < OP_COUNT; ++o) {
                                    if (!s.refused[o]) continue;
                                    h = frozen::fnvOf(h, o);
                                    h = frozen::fnvOf(h, s.refused[o]);
                                }
                                ++chunk.count;
                                chunk.answer = frozen::fnvOf(chunk.answer, h);
                                if (chunk.listed())
                                    printf("%s %#010x: %s after %llu instructions, %llu interpreted, %llu blocks, "
                                           "%llu entries, answered %016llx\n", chunk.name.c_str(), addrs[i],
                                           stopReasonName((StopReason)e.stop), (unsigned long long)e.steps,
                                           (unsigned long long)s.interpreted, (unsigned long long)s.blocks,
                                           (unsigned long long)s.entries, (unsigned long long)h);
                            }
                        };
                        const std::vector<uint32_t> mixaddrs = mixOf();
                        frozenSweep(mixaddrs.data(), mixaddrs.size(), "mix", 8);
                        if (jitdiff_scope == 2)
                            frozenSweep(img.functionStarts(), img.functionCount(), "table", 64);
                        chunk.end();
                        if (jitdiff_frozen.list) {
                            if (chunk.found()) return 0;
                            fprintf(stderr, "m32run-jit: no line %s\n", jitdiff_frozen.list);
                            return 2;
                        }
                        if (jitdiff_frozen.path) {
                            printf("  jit-diff runs: the JIT%s%s over %llu functions, which stop as:",
                                   jitdiff_mutate == JitMutation::None ? "" : ", told to commit ",
                                   Jit::mutationName(jitdiff_mutate), (unsigned long long)ran);
                            for (const auto& [k, v] : stops) printf(" %s x%d", stopReasonName((StopReason)k), v);
                            if (tampered) printf("; %llu tampered with", (unsigned long long)tampered);
                            printf("\n");
                        }
                        return frozen::finish(jitdiff_frozen, prefix + (jitdiff_scope == 1 ? "mix/" : ""),
                                              chunk.lines);
                    }
                    if (jitdiff_mutate != JitMutation::None || jitdiff_tamper) {
                        fprintf(stderr, "m32run-jit: --mutate and --tamper spoil the JIT its record is held to: "
                                        "they go with --frozen\n");
                        return 2;
                    }
                    auto sweep = [&](const uint32_t* addrs, size_t n,
                                     const char* what) {
                        printf("  three-way differential over %zu %s\n", n, what);
                        int agreed = 0, differ = 0, unstable = 0, cdiffer = 0;
                        const bool have_c = recompilerFunctionCount() != 0;
                        std::map<int, int> stops;
                        for (size_t i = 0; i < n; ++i) {
                            const uint32_t a = addrs[i];
                            const End ei = run(0, a, 0, false, nullptr, false);
                            if (!(ei == run(0, a, 0, false, nullptr, false))) {
                                ++unstable;
                                continue;
                            }
                            stops[ei.stop]++;
                            const End ej = run(2, a, 0, false, nullptr, false);
                            const bool cdiff =
                                have_c && !(run(1, a, 0, false, nullptr, false) == ei);
                            if (cdiff) ++cdiffer;
                            if (ei == ej) { ++agreed; continue; }
                            ++differ;
                            // Whether the generated C disagrees with the
                            // interpreter on the same function, which is the
                            // question that separates an emitter bug from a
                            // property of compiled execution: neither engine
                            // can present precise guest state at a fault,
                            // because the registers are still in the host's
                            // when the page goes missing.
                            printf("    %#010x \033[31mJIT differs\033[0m%s: stop %s/%s",
                                   a, cdiff ? " (so does the C)" : "",
                                   stopReasonName((StopReason)ei.stop),
                                   stopReasonName((StopReason)ej.stop));
                            for (int r = 0; r < 15; ++r)
                                if (ei.r[r] != ej.r[r])
                                    printf(" r%d=%#x/%#x", r, ei.r[r], ej.r[r]);
                            if (ei.hash != ej.hash) printf(" memory");
                            printf("\n");
                        }
                        printf("    %d agree, %d differ, %d not reproducible; "
                               "the C engine differs from the interpreter on %d\n",
                               agreed, differ, unstable, cdiffer);
                        printf("    of the %d compared, they stop as:", agreed + differ);
                        for (const auto& [k, v] : stops)
                            printf(" %s x%d", stopReasonName((StopReason)k), v);
                        printf("\n");
                    };

                    if (jitdiff_one) {
                        sweep(&jitdiff_one, 1, "function named on the command line");
                    } else {
                    const std::vector<uint32_t> mixaddrs = mixOf();
                    sweep(mixaddrs.data(), mixaddrs.size(),
                          "functions a real profile is made of");

                    // Every function the image declares, capped so the sweep
                    // stays a test rather than an afternoon.
                    std::vector<uint32_t> all;
                    const uint32_t* fs = img.functionStarts();
                    const size_t cap = jitdiff_scope == 2 ? SIZE_MAX : 1500;
                    for (uint32_t i = 0; i < img.functionCount() && all.size() < cap;
                         ++i)
                        all.push_back(fs[i]);
                    if (jitdiff_scope != 1)
                        sweep(all.data(), all.size(), "functions from the image table");
                    }
                }
#endif  // IOS32_JIT
            }

            if (do_benchmix) {
                std::vector<MixEntry> mix = theMix;
                MixEntry one{};
                if (!benchmix_one.empty()) {
                    size_t colon = benchmix_one.find(':');
                    one.addr = strtoul(benchmix_one.substr(0, colon).c_str(),
                                       nullptr, 0);
                    one.iters = colon == std::string::npos
                                    ? 4
                                    : (uint32_t)strtoul(
                                          benchmix_one.c_str() + colon + 1,
                                          nullptr, 0);
                    mix.assign(1, one);
                }
                // What re-entering the guest from here costs, before any of the
                // work does. It has to be measured and split out, because the
                // mix is weighted by a real profile and a real profile is full
                // of five-instruction calls: a getter can be a few per cent
                // of a profile and return after five. The guest reaches those
                // with a bl, this host with a whole call() setup, so left in
                // the total they would price the harness and call it the
                // engine. An unconditional `bx lr` is the shortest guest
                // function there is; found in the image rather than named, so
                // this stays true of whatever image it is pointed at.
                uint32_t bxlr = 0;
                for (uint32_t i = 0; i < img.header().n_code && !bxlr; ++i) {
                    const Record& in = img.code()[i];
                    if (in.op == OP_BX && in.rm == 14 && (in.cond & 0xF) == 0xE)
                        for (uint32_t s = 0; s < img.header().n_pcmap; ++s)
                            if (img.pcmap()[s] == i) {
                                bxlr = img.header().pcmap_base + s * 2 +
                                       ((in.flags & IF_THUMB) ? 1 : 0);
                                break;
                            }
                }
                double entry_ns = 0;
                if (bxlr) {
                    Interpreter probe(img, memory, loader);
                    probe.setUseRecompiler(false);
                    probe.setRecompilerInner(false);
                    const uint64_t n = 400000;
                    auto e0 = std::chrono::steady_clock::now();
                    for (uint64_t i = 0; i < n; ++i) {
                        probe.cpu().sp() = scratch + scratch_size - 4096;
                        probe.call(bxlr, {scratch}, budget);
                    }
                    entry_ns = std::chrono::duration<double, std::nano>(
                                   std::chrono::steady_clock::now() - e0)
                                   .count() /
                               n;
                }
                printf("  host call re-entry %.0f ns (measured at %#x, one "
                       "instruction and a return)\n",
                       entry_ns, bxlr);

                std::vector<uint64_t> ops(OP_COUNT, 0);
                // Only filled when IOS32_PAIRS asked for it. See
                // CpuState::pairCounts: this is the list a superinstruction
                // is chosen from.
                std::vector<uint64_t> pairs;
                uint64_t steps = 0, ndispatch = 0, entered = 0, ncalls = 0;
                uint64_t fused = 0;
                double bridge_ns = 0;
                std::map<std::string, uint32_t> unfinished;
                auto t0 = std::chrono::steady_clock::now();
                for (const MixEntry& e : mix) {
                    Interpreter probe(img, memory, loader);
                    // The interpreter is the product here for the same reason
                    // it is in --bench: the apps this engine exists for are the
                    // ones no recompiler can be built for. --bench-recompiler times
                    // the other engine over the identical mix.
                    probe.setUseRecompiler(bench_recompiler);
                    probe.setRecompilerInner(bench_recompiler);
                    // One iteration's histogram scaled by the count, the same
                    // bargain --bench makes: a call whose scratch struct is
                    // zeroed takes the same path every time.
                    probe.setOpCounts(true);
                    memset(memory.host(scratch), 0, scratch_size);
                    const uint64_t before = probe.steps();
                    const uint64_t fused_before = probe.fusedPairs();
                    StopReason r = StopReason::Returned;
                    for (uint32_t it = 0; it < e.iters; ++it) {
                        if (it == 1) probe.setOpCounts(false);
                        probe.cpu().sp() = scratch + scratch_size - 4096;
                        ++ncalls;
                        r = probe.call(e.addr, {scratch}, budget);
                        while (r == StopReason::ImportTrap) {
                            auto b0 = std::chrono::steady_clock::now();
                            BridgeResult br =
                                bridge.dispatch(probe, probe.stopImport());
                            bridge_ns +=
                                std::chrono::duration<double, std::nano>(
                                    std::chrono::steady_clock::now() - b0)
                                    .count();
                            ++ndispatch;
                            if (!br.handled) break;
                            r = probe.run(budget);
                        }
                        if (r != StopReason::Returned) break;
                    }
                    if (r != StopReason::Returned)
                        unfinished[stopReasonName(r)]++;
                    steps += probe.steps() - before;
                    // A delta, not a total times the iteration count: the
                    // op histogram is recorded for one iteration and scaled,
                    // and this counter is not -- it runs for all of them. The
                    // first version multiplied anyway and reported ninety-
                    // eight trillion fusions in a four-hundred-million-
                    // instruction mix, which is at least a number nobody
                    // could believe.
                    fused += probe.fusedPairs() - fused_before;
                    ++entered;
                    for (size_t i = 0; i < ops.size(); ++i)
                        ops[i] += probe.opCounts()[i] * e.iters;
                    // Weighted the same way, so a pair's share is a share of
                    // the mix rather than of whichever entry ran last.
                    if (!probe.pairCounts().empty()) {
                        if (pairs.empty())
                            pairs.assign(probe.pairCounts().size(), 0);
                        for (size_t i = 0; i < pairs.size(); ++i)
                            pairs[i] += probe.pairCounts()[i] * e.iters;
                    }
                }
                const double total_ns =
                    std::chrono::duration<double, std::nano>(
                        std::chrono::steady_clock::now() - t0).count();
                bridge_ns -= ndispatch * clock_ns;
                // The floor covers the one instruction it runs as well as the
                // entry, so the same instruction comes off the count it is
                // divided into.
                const double entry_total = ncalls * entry_ns;
                printf("  %llu entries, %llu instructions, %llu calls, %llu bridge\n",
                       (unsigned long long)entered, (unsigned long long)steps,
                       (unsigned long long)ncalls,
                       (unsigned long long)ndispatch);
                printf("    %.1f ms total, %.1f%% bridge (%.0f ns/call), "
                       "%.1f%% call re-entry, %.1f M instructions/s over the rest\n",
                       total_ns / 1e6, 100.0 * bridge_ns / total_ns,
                       ndispatch ? bridge_ns / ndispatch : 0.0,
                       100.0 * entry_total / total_ns,
                       (steps - ncalls) /
                           ((total_ns - bridge_ns - entry_total) / 1e3));
                // Which traps made up that bridge percentage, by name. The
                // percentage alone cannot say whether the serial section can be
                // shrunk; the names can. See IOS32_SYMHIST.
                bridge.reportSymbolHistogram();
                if (!unfinished.empty()) {
                    // A table entry that stops early is a table gone stale
                    // against its image, and the number it prints is then a
                    // measurement of the stopping rather than of the engine.
                    printf("    NOT ALL ENTRIES RETURNED:");
                    for (const auto& [name, n] : unfinished)
                        printf(" %s x%u", name.c_str(), n);
                    printf("\n");
                }
                std::vector<std::pair<uint64_t, const char*>> by_count;
                uint64_t counted = 0;
                for (size_t i = 0; i < ops.size(); ++i)
                    if (ops[i]) {
                        by_count.push_back({ops[i], irOpName((uint16_t)i)});
                        counted += ops[i];
                    }
                std::sort(by_count.rbegin(), by_count.rend());
                printf("    ops:");
                for (size_t i = 0; i < by_count.size() && i < 12; ++i)
                    printf(" %s %.1f%%", by_count[i].second,
                           100.0 * by_count[i].first / (counted ? counted : 1));
                printf("\n");
                if (fused)
                    printf("    %llu cmp+branch pairs answered as one (%.1f%% "
                           "of the instructions)\n",
                           (unsigned long long)fused,
                           100.0 * fused / (steps ? steps : 1));
                if (!pairs.empty()) {
                    std::vector<std::pair<uint64_t, size_t>> by_pair;
                    uint64_t npairs = 0;
                    for (size_t i = 0; i < pairs.size(); ++i)
                        if (pairs[i]) {
                            by_pair.push_back({pairs[i], i});
                            npairs += pairs[i];
                        }
                    std::sort(by_pair.rbegin(), by_pair.rend());
                    printf("    adjacent pairs (%llu counted, %.0f%% of the "
                           "instructions could start one):\n",
                           (unsigned long long)npairs,
                           100.0 * npairs / (counted ? counted : 1));
                    for (size_t i = 0; i < by_pair.size() && i < 14; ++i)
                        printf("      %5.2f%%  %-14s -> %s\n",
                               100.0 * by_pair[i].first / (npairs ? npairs : 1),
                               irOpName((uint16_t)(by_pair[i].second / OP_COUNT)),
                               irOpName((uint16_t)(by_pair[i].second % OP_COUNT)));
                }
                if (!benchmix_one.empty())
                    printf("    %#x x%u -> %llu instructions, %llu bridge\n", one.addr,
                           one.iters, (unsigned long long)steps,
                           (unsigned long long)ndispatch);
            }

            for (const std::string& spec : benchimports) {
                size_t colon = spec.find(':');
                std::string sym = spec.substr(0, colon);
                uint64_t iters = colon == std::string::npos
                                     ? 100000
                                     : strtoull(spec.c_str() + colon + 1, nullptr, 0);
                // "a+b" prices the two together, one after the other, and
                // reports the round trip. Some traps cannot be priced alone
                // without pricing the wrong thing: calling
                // _pthread_mutex_unlock a hundred thousand times on a mutex
                // nobody ever locked measures the untracked-unlock path and
                // says nothing about what a release costs, and calling
                // _pthread_mutex_lock alone measures the *recursive* acquire
                // after the first. What a guest does is the pair.
                std::vector<std::string> syms;
                for (size_t at = 0;;) {
                    const size_t plus = sym.find('+', at);
                    syms.push_back(sym.substr(at, plus - at));
                    if (plus == std::string::npos) break;
                    at = plus + 1;
                }
                std::vector<uint32_t> idxs;
                bool missing = false;
                for (const std::string& one : syms) {
                    uint32_t at = UINT32_MAX;
                    for (size_t i = 0; i < loader.imports().size(); ++i)
                        if (loader.imports()[i].symbol == one) at = (uint32_t)i;
                    if (at == UINT32_MAX) {
                        printf("  %s is not imported by this app\n", one.c_str());
                        missing = true;
                        break;
                    }
                    idxs.push_back(at);
                }
                if (missing) continue;
                const uint32_t idx = idxs[0];
                (void)idx;
                Interpreter probe(img, memory, loader);
                probe.setUseRecompiler(false);
                // Two short strings that differ near the end, a destination
                // clear of both, and a length: enough for any of the string
                // and memory shims to do real work rather than return on the
                // first byte.
                const uint32_t s1 = scratch + 0x100, s2 = scratch + 0x200,
                               dst = scratch + 0x400;
                memcpy(memory.host(s1), "libSystem/CoreFoundation/32", 28);
                memcpy(memory.host(s2), "libSystem/CoreFoundation/64", 28);
                probe.cpu().sp() = scratch + scratch_size - 4096;
                auto t0 = std::chrono::steady_clock::now();
                for (uint64_t it = 0; it < iters; ++it) {
                    for (uint32_t one : idxs) {
                        probe.cpu().r[0] = sym == "_memcpy" ? dst : s1;
                        probe.cpu().r[1] = sym == "_memcpy" ? s1 : s2;
                        probe.cpu().r[2] = 27;
                        probe.cpu().r[3] = 0;
                        probe.cpu().lr() = kReturnSentinel;
                        if (!bridge.dispatch(probe, one).handled) {
                            printf("  %s unhandled\n", sym.c_str());
                            it = iters;
                            break;
                        }
                    }
                }
                const double ns = std::chrono::duration<double, std::nano>(
                                      std::chrono::steady_clock::now() - t0)
                                      .count();
                printf("  %-24s %.0f ns/%s  (%.2f M/s)\n", sym.c_str(),
                       ns / iters, idxs.size() > 1 ? "pair" : "call",
                       1e3 * iters / ns);

                // ---- and the same traps the way a guest takes them
                //
                // The line above calls ObjCBridge::dispatch directly, so it
                // prices the *shim* and nothing around it. What a guest pays is
                // the shim plus the stop: the interpreter loop returns
                // StopReason::ImportTrap, the caller runs dispatch, and the loop
                // is re-entered. --bench prices that round trip at 33 ns on this
                // Mac, which for a trap whose body is two guest words is several
                // times the body -- and until the SjLj pair was answered inside
                // the loop, that was the entire cost of 100% of what a Unity
                // guest traps for.
                //
                // Driven by pointing lr at the trap the pc is already on, so the
                // "return" from each trap is the next one. That is the only way
                // to get a run of traps with no guest instructions between them
                // out of an image whose code was lowered offline -- and it is
                // also exactly the loop the measurement is about.
                //
                // Which shape each round takes says which engine answered:
                // StepLimit means the loop absorbed the whole budget without
                // stopping, ImportTrap means this trap left the loop. Both are
                // counted as traps and both are inside the timed region, so the
                // number is what a guest would really pay -- including the one
                // trap in kFastTrapRun that the loop hands out on purpose to
                // keep the pump's cadence.
                {
                    Interpreter loop(img, memory, loader);
                    loop.setUseRecompiler(false);
                    // A frame the SjLj pair will accept, and harmless to
                    // anything else: it is scratch the probe owns.
                    const uint32_t frame = scratch + 0x800;
                    memory.write<uint32_t>(frame, 0);
                    double total = 0.0;
                    bool unhandled = false;
                    for (uint32_t one : idxs) {
                        const uint32_t trap = loader.imports()[one].trap_addr;
                        loop.cpu().sp() = scratch + scratch_size - 4096;
                        loop.cpu().pc() = trap;
                        uint64_t done = 0;
                        const auto l0 = std::chrono::steady_clock::now();
                        while (done < iters) {
                            loop.cpu().r[0] = frame;
                            loop.cpu().r[1] = s2;
                            loop.cpu().r[2] = 27;
                            loop.cpu().lr() = trap;
                            const StopReason r = loop.run(kFastTrapRun);
                            if (r == StopReason::StepLimit) {
                                done += kFastTrapRun;
                            } else if (r == StopReason::ImportTrap) {
                                if (!bridge.dispatch(loop, loop.stopImport())
                                         .handled) {
                                    unhandled = true;
                                    break;
                                }
                                ++done;
                            } else {
                                unhandled = true;
                                break;
                            }
                        }
                        total += std::chrono::duration<double, std::nano>(
                                     std::chrono::steady_clock::now() - l0)
                                     .count();
                        if (unhandled) break;
                    }
                    if (unhandled) {
                        printf("  %-24s not priceable through the loop\n", "");
                    } else {
                        printf("  %-24s %.0f ns/%s through the interpreter "
                               "loop\n", "", total / iters,
                               idxs.size() > 1 ? "pair" : "call");
                    }
                }
            }
            return 0;
        }
