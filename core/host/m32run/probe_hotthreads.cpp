// Part of core/host/m32run.cpp: main's probe --hotthreads.
        if (hotthreads_fn) {
            hdr("a profile counts the thread that armed it");
            // Two interpreters over the one image on two host threads, as a
            // session's main context and a guest thread are, and the two
            // profiles that count where instructions go armed and reported
            // across them in each order: the frame's, which the bridge arms
            // at one present and reports at the next, and the one a call
            // arms for itself once it has run long enough (IOS32_HOTARM
            // lowers that to something an offline run reaches). What is read
            // off each step is how many instructions each thread ran in the
            // loop of the facilities on a profile's account, which is that
            // thread's own number: the whole of a frame for the thread whose
            // frame it is, a window of each period for the thread whose call
            // it is, and nothing for anybody else, before a report and after
            // it. The function is a loop inside a loop whose outer count is
            // its second argument, so there is a call too short to arm
            // anything and one long enough for several periods.
            //
            // stderr has the profiles' own lines, as a device's log has, with
            // a line of this probe's between the steps so that a check can
            // say which step a line was said in.
            const uint32_t scratch = kMixScratch;
            std::string herr;
            if (!memory.mapRange(scratch, kMixScratchSize, kProtRead | kProtWrite, &herr) ||
                !memory.commit(&herr)) {
                fprintf(stderr, "error: %s\n", herr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, kMixScratchSize);
            constexpr uint64_t kSlice = 131072;
            constexpr uint32_t kShort = 1000, kLong = 60000;
            const uint32_t half = kMixScratchSize / 2;
            Interpreter mainp(img, memory, loader);
            mainp.setUseRecompiler(false);
            mainp.setRecompilerInner(false);
            mainp.cpu().sp() = scratch + half - 4096;
            auto said = [](const char* what, uint64_t n) {
                printf("  %-62s  %llu\n", what, (unsigned long long)n);
            };
            auto step = [](const char* name) {
                fflush(stdout);
                fprintf(stderr, "m32run: hotthreads: %s\n", name);
            };
            // One whole call on the calling thread: what it ran, and how
            // much of that a profile counted.
            struct Ran { uint64_t instructions, counted; };
            auto whole = [&](Interpreter& p, uint32_t arg0, uint32_t outer) {
                const uint64_t steps = p.steps(), counted = profileCountedHere();
                StopReason r = p.call(hotthreads_fn, {arg0, outer}, kSlice);
                while (r == StopReason::StepLimit) r = p.run(kSlice);
                return Ran{p.steps() - steps, profileCountedHere() - counted};
            };

            // The other thread, which is handed one thing to do at a time
            // and is the same host thread for all of them: a profile's claim
            // is a thread's.
            std::mutex mu;
            std::condition_variable cv;
            std::function<void()> job;
            bool quit = false;
            std::unique_ptr<Interpreter> otherp;
            std::thread other([&] {
                armFaultStack();
                otherp.reset(new Interpreter(img, memory, loader));
                otherp->setUseRecompiler(false);
                otherp->setRecompilerInner(false);
                otherp->cpu().sp() = scratch + kMixScratchSize - 4096;
                std::unique_lock<std::mutex> lock(mu);
                for (;;) {
                    cv.wait(lock, [&] { return quit || job; });
                    if (!job) break;
                    job();
                    job = nullptr;
                    cv.notify_all();
                }
                otherp.reset();
            });
            auto on_other = [&](std::function<void()> f) {
                std::unique_lock<std::mutex> lock(mu);
                job = std::move(f);
                cv.notify_all();
                cv.wait(lock, [&] { return !job; });
            };
            auto other_whole = [&](uint32_t outer) {
                Ran ran{};
                on_other([&] { ran = whole(*otherp, scratch + half, outer); });
                return ran;
            };
            // A long call on the other thread, begun and then taken a number
            // of instructions further at a time, so that this thread can arm
            // and report in the middle of it.
            StopReason long_r = StopReason::Returned;
            auto other_begin = [&] {
                on_other([&] {
                    long_r = otherp->call(hotthreads_fn, {scratch + half, kLong}, kSlice);
                });
            };
            auto other_on = [&](uint64_t instructions) {
                uint64_t counted = 0;
                on_other([&] {
                    const uint64_t until = instructions ? otherp->steps() + instructions : ~0ull;
                    const uint64_t before = profileCountedHere();
                    while (long_r == StopReason::StepLimit && otherp->steps() < until)
                        long_r = otherp->run(kSlice);
                    counted = profileCountedHere() - before;
                });
                return counted;
            };
            const uint64_t period = selfProfilePeriod();
            said("report period", period);
            said("window of each period", selfProfileWindow());

            // A frame's profile, and then nobody's.
            step("frame 1");
            armFrameProfile(&mainp);
            Ran ran = whole(mainp, scratch, kShort);
            reportFrameProfile(&mainp);
            said("a short call, instructions", ran.instructions);
            said("frame 1: counted on its thread", ran.counted);
            step("after frame 1");
#if IOS32_JIT
            // Where the session has a JIT (IOS32_ENGINE=jit), what the two
            // calls below were to it: slices it was not handed because a
            // facility was armed, and instructions it ran inside blocks.
            const Jit::Stats jit_before = session_jit.jit ? session_jit.jit->stats() : Jit::Stats();
#endif
            said("after frame 1's report: counted on its thread", whole(mainp, scratch, kShort).counted);
            said("after frame 1's report: counted on another thread", other_whole(kShort).counted);
#if IOS32_JIT
            if (session_jit.jit) {
                const Jit::Stats jit_after = session_jit.jit->stats();
                const size_t facility = size_t(JitSliceReason::Facility);
                said("after frame 1's report: slices kept from the JIT for a facility",
                     jit_after.slices_elsewhere[facility] - jit_before.slices_elsewhere[facility]);
                said("after frame 1's report: instructions run inside blocks",
                     jit_after.in_blocks - jit_before.in_blocks);
            }
#endif

            // A frame of twenty million instructions, in calls none of which
            // is long enough to arm a profile of its own. It is counted by
            // samples past its first million: what was counted is a small
            // part of it and what the report says is about the whole.
            step("a long frame");
            armFrameProfile(&mainp);
            ran = {};
            for (int i = 0; i < 40; ++i) {
                const Ran one = whole(mainp, scratch, kShort);
                ran.instructions += one.instructions;
                ran.counted += one.counted;
            }
            reportFrameProfile(&mainp);
            said("a long frame: instructions", ran.instructions);
            said("a long frame: counted on its thread", ran.counted);
            said("after the long frame's report: counted on its thread",
                 whole(mainp, scratch, kShort).counted);

            // A call arms its own profile on the other thread while a frame's
            // is out on this one, counts the window of its first period
            // there, and goes on after the frame's report.
            step("frame 2");
            armFrameProfile(&mainp);
            other_begin();
            said("a long call under frame 2: counted on its thread", other_on(period + period / 2));
            ran = whole(mainp, scratch, kShort);
            reportFrameProfile(&mainp);
            said("frame 2: counted on its thread", ran.counted);
            step("after frame 2");
            said("after frame 2's report: counted on its thread", whole(mainp, scratch, kShort).counted);
            {
                const uint64_t from = otherp->steps();
                const uint64_t counted = other_on(0);
                said("the long call after frame 2: instructions", otherp->steps() - from);
                said("the long call after frame 2: counted on its thread", counted);
            }

            // The other way round: the call's profile is armed and counting
            // its windows, and a frame's is armed and reported in the middle
            // of it.
            step("before frame 3");
            other_begin();
            said("a second long call before frame 3: counted on its thread", other_on(2 * period));
            step("frame 3");
            armFrameProfile(&mainp);
            ran = whole(mainp, scratch, kShort);
            reportFrameProfile(&mainp);
            said("frame 3: counted on its thread", ran.counted);
            step("after frame 3");
            said("after frame 3's report: counted on its thread", whole(mainp, scratch, kShort).counted);
            {
                const uint64_t from = otherp->steps();
                const uint64_t counted = other_on(0);
                said("the second long call after frame 3: instructions", otherp->steps() - from);
                said("the second long call after frame 3: counted on its thread", counted);
            }

            // A frame armed at a present on this thread and reported at the
            // next on the other: there is nothing of it for that thread to
            // say, and it is over.
            step("frame 3b");
            armFrameProfile(&mainp);
            ran = whole(mainp, scratch, kShort);
            on_other([&] { reportFrameProfile(otherp.get()); });
            said("frame 3b: counted on its thread", ran.counted);
            said("after frame 3b's report from another thread: counted on its thread",
                 whole(mainp, scratch, kShort).counted);
            said("after frame 3b's report from another thread: counted on that thread", other_whole(kShort).counted);

            // A frame that does not end: armed and not reported while the
            // other thread's call runs through period after period, a
            // window of each.
            step("frame 4");
            armFrameProfile(&mainp);
            other_begin();
            said("a third long call under a frame that does not end: counted", other_on(0));

            // And the session's end with that frame's profile still out,
            // then a call that arms itself in the next: the claim the frame
            // left on this thread is no claim there.
            step("the next session");
            on_other([&] { releaseProfileCounts(otherp->codeCount()); });
            other_begin();
            said("the next session's long call: counted on its thread", other_on(0));
            said("the next session: counted on the thread the frame was left on",
                 whole(mainp, scratch, kShort).counted);
            reportFrameProfile(&mainp);
            said("...and after the report it owed", whole(mainp, scratch, kShort).counted);

            {
                std::lock_guard<std::mutex> lock(mu);
                quit = true;
            }
            cv.notify_all();
            other.join();
            return 0;
        }
