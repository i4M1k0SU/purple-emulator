// Part of core/host/m32run.cpp: main's probe --cpucensus.
        if (cpucensus_fn) {
            hdr("a CPU census by host thread");
            // The line the app's stall watch logs every ten seconds
            // (ObjCBridge::cpuCensus), taken here by hand over threads whose
            // spending is known: a guest thread on a host thread of its own,
            // going round the function named for as long as the probe lasts
            // (a count of turns of nought is four thousand million of them,
            // whichever engine runs it), a host thread with a name that
            // does nothing else, a block on a queue with a label that works
            // and sleeps by turns, and this thread, which sleeps. Then the
            // named thread ends and another begins, for the census after: a
            // thread that has gone is not in it and one that is new is
            // counted from nothing. And many censuses more, for what the
            // process is left holding of the rights task_threads hands out.
            // Before any of them, one census of the process with nothing
            // running in it.
            //
            // The lines are on stdout, each after a line of this probe's
            // saying which it is.
            std::atomic<bool> stop{false}, stop_first{false};
            auto burn = [](std::atomic<bool>& until) {
                volatile uint64_t n = 0;
                while (!until.load(std::memory_order_relaxed)) n = n + 1;
            };
            // The first census is what the next is taken from, and says
            // nothing.
            const std::string none = bridge.cpuCensus();
            printf("  the first census says %s\n", none.empty() ? "nothing" : none.c_str());
            // Before anything of the probe's runs, a census of the process
            // asleep: what the end of the line -- the process's instructions
            // retired, its cycles, its clock, its energy -- says of no work,
            // to be read against the same of the threads below.
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
            printf("  the census over 0.3 s asleep:\n  %s\n", bridge.cpuCensus().c_str());
            const uint32_t guest = bridge.createThread(cpucensus_fn, 0);
            printf("  the guest thread's identity is %s\n", guest ? "made" : "not made");
            std::thread named([&] {
                pthread_setname_np("ios32.census.spin");
                burn(stop_first);
            });
            dispatch_queue_t queue = dispatch_queue_create("ios32.census.queue", DISPATCH_QUEUE_SERIAL);
            std::atomic<bool>* stop_queue = &stop;
            std::atomic<bool> queue_done{false};
            std::atomic<bool>* queue_ended = &queue_done;
            dispatch_async(queue, ^{
                while (!stop_queue->load(std::memory_order_relaxed)) {
                    const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(2);
                    volatile uint64_t n = 0;
                    while (std::chrono::steady_clock::now() < until) n = n + 1;
                    std::this_thread::sleep_for(std::chrono::milliseconds(6));
                }
                queue_ended->store(true, std::memory_order_relaxed);
            });
            std::this_thread::sleep_for(std::chrono::milliseconds(400));
            printf("  the census after 0.4 s:\n  %s\n", bridge.cpuCensus().c_str());

            stop_first.store(true);
            named.join();
            std::atomic<bool> stop_second{false};
            std::thread late([&] {
                pthread_setname_np("ios32.census.late");
                burn(stop_second);
            });
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
            printf("  the census 0.3 s on, one thread gone and one new:\n  %s\n", bridge.cpuCensus().c_str());

            // What is held of this thread's port, which every census is
            // handed a right to.
            const mach_port_t self = pthread_mach_thread_np(pthread_self());
            mach_port_urefs_t before = 0, after = 0;
            mach_port_get_refs(mach_task_self(), self, MACH_PORT_RIGHT_SEND, &before);
            const auto t0 = std::chrono::steady_clock::now();
            constexpr int kMore = 200;
            std::string last;
            for (int i = 0; i < kMore; ++i) last = bridge.cpuCensus();
            const double us = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - t0).count();
            mach_port_get_refs(mach_task_self(), self, MACH_PORT_RIGHT_SEND, &after);
            printf("  rights held on this thread's port after %d censuses more: %s (%u, %u)\n", kMore,
                   after == before ? "as before" : "MORE", before, after);
            printf("  a census took %.0f us\n", us / kMore);
            // And of those censuses, the last: this thread took them.
            for (int i = 0; i < 2000; ++i) last = bridge.cpuCensus();
            (void)last;
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
            const auto t1 = std::chrono::steady_clock::now();
            while (std::chrono::steady_clock::now() - t1 < std::chrono::milliseconds(150)) {
                volatile uint64_t n = 0;
                for (int i = 0; i < 100000; ++i) n = n + 1;
            }
            printf("  the census over those censuses:\n  %s\n", bridge.cpuCensus().c_str());

            stop.store(true);
            stop_second.store(true);
            late.join();
            while (!queue_done.load(std::memory_order_relaxed))
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            dispatch_release(queue);
            return 0;
        }
