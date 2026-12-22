// Part of core/host/m32run.cpp: main's probe --hotwindow.
        if (hotwindow_fn) {
            hdr("the self-armed profile counts a window");
            // One guest call that runs long enough to arm the profile the
            // interpreter arms for itself (IOS32_HOTARM lowers the trigger to
            // something an offline run reaches), driven in slices the size a
            // device's callbacks are cut into. What is read off it is where
            // the instructions were run: the instrumented loop has a count of
            // its own on that profile's account, and with a window of each
            // report period counted and the plain loop run for the rest, the
            // count is a fraction of the call. IOS32_HOTWINDOW=1 is the arm
            // in which the whole period is counted, as it was, and the
            // reports of the two are what a check compares -- they are on
            // stderr, where a device's are.
            const uint32_t scratch = kMixScratch;
            std::string herr;
            if (!memory.mapRange(scratch, kMixScratchSize, kProtRead | kProtWrite, &herr) ||
                !memory.commit(&herr)) {
                fprintf(stderr, "error: %s\n", herr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, kMixScratchSize);
            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
            probe.cpu().sp() = scratch + kMixScratchSize - 4096;
            constexpr uint64_t kSlice = 131072;
            const uint64_t counted_before = selfProfileCounted();
            const auto t0 = std::chrono::steady_clock::now();
            StopReason r = probe.call(hotwindow_fn, {scratch}, kSlice);
            while (r == StopReason::StepLimit) r = probe.run(kSlice);
            const double ms = std::chrono::duration<double, std::milli>(
                                  std::chrono::steady_clock::now() - t0).count();
            printf("  %-34s  %s\n", "the call", stopReasonName(r));
            printf("  %-34s  %.1f ms\n", "it took", ms);
            printf("  %-34s  %llu\n", "instructions", (unsigned long long)probe.steps());
            printf("  %-34s  %llu\n", "report period",
                   (unsigned long long)selfProfilePeriod());
            printf("  %-34s  %llu\n", "window of each period",
                   (unsigned long long)selfProfileWindow());
            printf("  %-34s  %llu\n", "run in the instrumented loop",
                   (unsigned long long)(selfProfileCounted() - counted_before));
            return 0;
        }
