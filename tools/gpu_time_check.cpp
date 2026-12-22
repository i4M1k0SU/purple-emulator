// The rule the GPU's time is added up by, with no GPU: core/include/ios32/gpu_time.h
// as the app compiles it, handed intervals a completion handler would hand it.
//
//     gpu_time_check          every case, a line each: its name and the microseconds taken
//     gpu_time_check cost     what one note costs, on and off, in nanoseconds (said, not held)
//
// tests/checks/graphics.py holds the first to the numbers written there. The
// renderer that calls note() needs a Metal device and a display, which
// m32run has not; what it is asked to get right is which buffers it notes,
// and that is read from its source by the same check.
#include "ios32/gpu_time.h"

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

using ios32::GpuTime;

namespace {

struct Interval {
    double start, end;
};

long long microseconds(double seconds) { return std::llround(seconds * 1e6); }

// A meter that is on, given the intervals in the order written, and what it
// then has.
long long taken(const std::vector<Interval>& intervals) {
    GpuTime t;
    t.setWanted(true);
    for (const Interval& i : intervals) t.note(i.start, i.end);
    return microseconds(t.take());
}

void say(const char* name, long long us) { std::printf("%-28s %lld\n", name, us); }

int cost() {
    static GpuTime t;
    const int n = 20'000'000;
    for (int on = 0; on < 2; ++on) {
        t.setWanted(on);
        const auto t0 = std::chrono::steady_clock::now();
        for (int i = 1; i <= n; ++i) {
            // What the renderer does in front of a commit, and what its
            // handler does when the buffer has completed.
            if (t.wanted()) t.note(i * 1e-3, i * 1e-3 + 5e-4);
        }
        const auto t1 = std::chrono::steady_clock::now();
        std::printf("%s: %.2f ns a buffer (%.3f s taken)\n", on ? "on " : "off",
                    std::chrono::duration<double, std::nano>(t1 - t0).count() / n, t.take());
    }
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc > 1 && !std::strcmp(argv[1], "cost")) return cost();
    if (argc > 1) {
        std::fprintf(stderr, "usage: gpu_time_check [cost]\n");
        return 2;
    }

    // ---- one queue's buffers, in the order they were committed
    say("one", taken({{10.000, 10.004}}));
    say("apart", taken({{10.000, 10.004}, {10.010, 10.013}}));
    // Two in flight at once: the millisecond they share is one millisecond.
    say("overlapping", taken({{10.000, 10.004}, {10.003, 10.006}}));
    say("inside", taken({{10.000, 10.010}, {10.002, 10.005}}));
    say("the same twice", taken({{10.000, 10.004}, {10.000, 10.004}}));
    say("touching", taken({{10.000, 10.004}, {10.004, 10.006}}));
    say("a chain of three", taken({{10.000, 10.004}, {10.003, 10.007}, {10.006, 10.008}}));
    // Out of order, behind time already counted: nothing, so the sum is
    // short of the union (7000) and never over it.
    say("late", taken({{10.010, 10.013}, {10.000, 10.004}}));

    // ---- what is no interval
    say("never started", taken({{0, 10.004}}));
    say("never completed", taken({{10.000, 0}}));
    say("neither", taken({{0, 0}}));
    say("no time at all", taken({{10.004, 10.004}}));
    say("backwards", taken({{10.005, 10.004}}));
    say("not a number", taken({{std::nan(""), 10.004}, {10.000, std::nan("")}}));

    // ---- the windows of the asker
    {
        GpuTime t;
        t.setWanted(true);
        t.note(10.000, 10.004);
        say("a window", microseconds(t.take()));
        say("taken again", microseconds(t.take()));
        // What was counted in the last window is not counted in this one.
        t.note(10.003, 10.006);
        say("the next window", microseconds(t.take()));
    }

    // ---- off
    {
        GpuTime t;
        t.note(10.000, 10.004);
        say("off from the start", microseconds(t.take()));
        std::printf("%-28s %d\n", "wanted, off", t.wanted());
        t.setWanted(true);
        std::printf("%-28s %d\n", "wanted, on", t.wanted());
        t.note(10.000, 10.004);
        t.setWanted(false);
        t.note(10.010, 10.013);
        say("turned off", microseconds(t.take()));
        // Turned on again it starts from nothing, and from now.
        t.note(10.020, 10.023);
        t.setWanted(true);
        say("turned on again", microseconds(t.take()));
        t.note(10.030, 10.033);
        say("and noting", microseconds(t.take()));
    }

    // ---- from Metal's threads
    //
    // Four threads note the same intervals, each in order: every interval is
    // counted by whichever thread reaches it first and by no other, so the
    // sum is the one thread's whatever the interleaving -- unless two of
    // them are in the sum at once. In 1024ths of a second, so that the sum
    // is exact.
    {
        GpuTime t;
        t.setWanted(true);
        static const int n = 200000;
        std::vector<std::thread> threads;
        for (int k = 0; k < 4; ++k) {
            threads.emplace_back([&t] {
                for (int i = 1; i <= n; ++i) t.note(i / 512.0, i / 512.0 + 1 / 1024.0);
            });
        }
        for (std::thread& th : threads) th.join();
        const double sum = t.take();
        std::printf("%-28s %d\n", "four threads", sum == n / 1024.0);
    }
    return 0;
}
