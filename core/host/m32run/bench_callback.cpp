// Part of core/host/m32run.cpp: main's benchmark --bench-callback: what one call into the guest costs.
        // --bench-callback FN[:N[:STANDIN]] -- what ObjCBridge::callGuest
        // costs, which is what every framework call into the guest pays around
        // the guest's own code: a trampoline's IMP, a block, a run loop
        // source, a function pointer. FN is a guest function; one that answers
        // at once prices the call. N calls a round, the least of five rounds,
        // beside what making and dropping an Interpreter alone costs, which is
        // the part of a call that made the session's per-image tables again
        // every time. STANDIN, a function that begins by pushing, is where one
        // interpreter is given a stand-in of its own: whether interpreters made
        // over the session point at its tables (Interpreter::SessionCode), and
        // that the one given a stand-in takes a copy and leaves the session's
        // as it was.
        if (!benchcallbacks.empty()) {
            hdr("bench: calls into the guest");
            // callGuest refuses until the session has run guest code, which it
            // learns at the first trap through the bridge's locked door.
            {
                Interpreter warm(img, memory, loader);
                warm.cpu().lr() = 0;
                bridge.dispatch(warm, loader.importIndexForTrap(loader.trapForSymbol("_getpid")));
            }
            for (const std::string& spec : benchcallbacks) {
                char* at = nullptr;
                const uint32_t addr = static_cast<uint32_t>(strtoul(spec.c_str(), &at, 0));
                const uint64_t n = *at == ':' ? strtoull(at + 1, &at, 0) : 20000;
                const uint32_t standin = *at == ':' ? static_cast<uint32_t>(strtoul(at + 1, &at, 0)) : 0;
                if (standin) {
                    Interpreter first(img, memory, loader), second(img, memory, loader);
                    const uint32_t before = second.standinCount();
                    second.addStandin(standin, StandinId::StbiZlibDecodeMallocGuesssize);
                    Interpreter third(img, memory, loader);
                    printf("  interpreters made over the session share its tables: %s; one given a "
                           "stand-in keeps a copy of its own: %s, with %u stand-ins where it had %u; and "
                           "the next is given the session's: %s, with %u\n",
                           first.sharesSessionCode() ? "yes" : "no",
                           second.sharesSessionCode() ? "no" : "yes", second.standinCount(), before,
                           third.sharesSessionCode() ? "yes" : "no", third.standinCount());
                }
                double made = 1e300, called = 1e300;
                uint64_t failed = 0, answered = 0, first_answer = 0;
                std::string why;
                for (int round = 0; round < 5; ++round) {
                    auto t0 = std::chrono::steady_clock::now();
                    for (uint64_t i = 0; i < n; ++i) {
                        Interpreter one(img, memory, loader);
                        asm volatile("" : : "r"(&one) : "memory");
                    }
                    auto t1 = std::chrono::steady_clock::now();
                    made = std::min(made, std::chrono::duration<double, std::nano>(t1 - t0).count() / n);
                    t0 = std::chrono::steady_clock::now();
                    for (uint64_t i = 0; i < n; ++i) {
                        uint64_t result = 0;
                        if (!bridge.callGuest(addr, {}, {}, &result, &why)) {
                            ++failed;
                            continue;
                        }
                        if (!answered++) first_answer = result;
                        else if (result != first_answer) ++failed;
                    }
                    t1 = std::chrono::steady_clock::now();
                    called = std::min(called, std::chrono::duration<double, std::nano>(t1 - t0).count() / n);
                }
                printf("  %#x: an interpreter made and dropped %.0f ns, a call into the guest %.0f ns, the "
                       "least of 5 rounds of %llu; %llu answered %llu, %llu did not%s%s\n",
                       addr, made, called, (unsigned long long)n, (unsigned long long)answered,
                       (unsigned long long)first_answer, (unsigned long long)failed,
                       why.empty() ? "" : ": ", why.c_str());
            }
            return 0;
        }
