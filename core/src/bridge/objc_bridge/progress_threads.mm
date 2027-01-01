// Part of core/src/bridge/objc_bridge.mm: the progress line, guest threads on host threads, and their reports.
uint64_t ObjCBridge::GuestThread::stepsSoFar() const {
    return interpreter ? interpreter->steps() : 0;
}

// Every native -> guest call, counted. Also logged until the noise outweighs
// the value: watching which callbacks UIKit actually makes, and how far each
// gets, is the only way to see the guest running from the outside.
//
// Here rather than beside the trampoline that increments it, because the stall
// watch below prints it too and the trampoline's own file scope is anonymous.
// Mirroring it into an atomic was tried instead and is the wrong answer: the
// mirror is written by logProgress, so a line that logProgress alone prints
// reports the value from the last time it printed -- which for a guest that
// only ever reaches the watch is zero for ever: "0 callbacks" in a log that has
// a callback into the guest in it.
uint64_t g_trampoline_calls = 0;
// When logProgress last ran, so the watch can tell whether the count has
// already printed one. Written from the trampoline's thread and read from the
// watch's, hence the atomic; a file static rather than a member because there
// is one of these per process, as the counter above is.
std::atomic<double> g_last_progress_at{0.0};
// How stale the progress line may get before the watch prints one itself. Long
// next to kStallWatchEvery on purpose: this is a heartbeat and not an alarm,
// and a guest that is making callbacks is already printing one every five
// hundred of them.
constexpr double kProgressWatchEvery = 8.0;
// And how soon after one the count may print another. A guest whose worker asks
// the main thread for the next frame and waits for it, over and over, while
// the game is paused, makes eighty thousand callbacks a second: a hundred and
// sixty blocks of fifteen lines in each, ten thousand of them in one walk.
static bool progressIsDue() {
    return std::fabs(CFAbsoluteTimeGetCurrent() - g_last_progress_at.load(std::memory_order_relaxed)) >= 1.0;
}

// What one displayed frame cost, and who spent it.
//
// Counted at presentRenderbuffer:, which both backends answer and which is the
// guest saying "this frame is finished" -- see the increment of presented_ that
// this sits beside.
//
// guest_steps_ is the main context's own count, kept in callGuest; every guest
// thread keeps its own in its Interpreter. The difference between two presents
// is therefore the frame split into what the game loop ran and what everybody
// else ran while it did, and that split is the whole of the question a frame
// rate cannot answer. The case it was written for is a guest with a thread
// running an OpenCV Haar cascade flat out: its camera chain runs at twenty-nine
// frames a second, and its display sits at two thirds of one. "The interpreter
// is slow" and "the main context is not being let run" both predict that rate
// and want opposite work done about it.
//
// The counts are read while the workers are still moving, exactly as the
// per-thread heartbeat reads them: a step count is a number that only goes up,
// so a torn read is a slightly stale rate and never a wrong one.
void ObjCBridge::noteFrameCost() {
    const double now = CFAbsoluteTimeGetCurrent();
    uint64_t others = retired_thread_steps_;
    for (const GuestThread& t : threads_) others += t.stepsSoFar();
    const uint64_t main_steps = guest_steps_;
    ++frames_seen_;
    const double then = last_frame_at_;
    const uint64_t was_main = last_frame_main_, was_others = last_frame_others_;
    const uint64_t was_camera = last_frame_camera_;
    last_frame_at_ = now;
    last_frame_main_ = main_steps;
    last_frame_others_ = others;
    last_frame_camera_ = camera_steps_;
    // The frame a profile was armed over ends at this present, whatever it
    // cost. The end used to sit further down, past the return that skips a
    // fast frame's line, so a profile armed on a slow frame stayed armed until
    // the next slow frame or the three hundredth -- ten seconds at thirty
    // frames a second. Under the JIT that is ten seconds of the main context
    // interpreted, since a profiled slice runs in the facilities' loop and not
    // in blocks: a guest whose level begins with a load frame of a second gave
    // a sample of the level's first fifteen seconds that found the main thread
    // in the interpreter for a third of its time -- 2.4 million slices
    // "interpreted because a debug facility was armed" in a five-minute
    // session. With no interpreter of the frame's to report from, the profile
    // is ended all the same; see reportFrameProfile.
    const bool profile_ended = frame_profile_armed_;
    if (frame_profile_armed_) {
        frame_profile_armed_ = false;
        reportFrameProfile(current_);
    }
    if (then == 0.0) return;
    const double dt = now - then;
    if (dt <= 0.0) return;
    // A frame nobody would notice is not worth a line; a sample of them is,
    // because a slow frame means nothing without knowing what a fast one cost.
    // Sixteen milliseconds is the frame the guest asked for, and anything past
    // a tenth of a second is a frame a person sees go by.
    if (dt < 0.1 && frames_seen_ > 4 && frames_seen_ % 300 != 0) return;
    const uint64_t dmain = main_steps - was_main;
    const uint64_t dother = others - was_others;
    const uint64_t dcam = camera_steps_ - was_camera;
    NSLog(@"ios32: frame %llu took %.0f ms: %llu instructions on the main "
          @"context (%.1f M/s), %llu of them the camera's delegate, and %llu on "
          @"the other threads (%.1f M/s)",
          (unsigned long long)frames_seen_, dt * 1000.0,
          (unsigned long long)dmain, dmain / dt / 1e6,
          (unsigned long long)dcam,
          (unsigned long long)dother, dother / dt / 1e6);
    // A quarter of a second is long enough that a person watching sees it, and
    // the next pump says where everybody was while it happened. Rate-limited
    // against the pump's own clock rather than fired on every slow frame: a
    // guest at two thirds of a frame a second is slow for minutes at a time,
    // and fifteen lines of census per frame would bury the thing they are
    // there to explain.
    if (dt >= 0.25 && now - last_pump_report_ >= 2.0) report_after_frame_ = true;

    // And where this context's own instructions went, which is the question
    // the split above raises and cannot answer.
    //
    // The self-armed profile fires on a call that runs two hundred million
    // instructions without returning, because that is a stall. A frame is not
    // a stall: a guest's repaint callback can be eighty-eight million and
    // return, once a second, and it is the number that sets the frame rate. So
    // the profile never once looked at it, and three rounds went by reading a
    // worker's profile and fixing a worker -- a cascade evaluator, then a
    // spinlock -- while the main context's eighty-eight million did not move by
    // a tenth of a per cent.
    //
    // Armed over one frame and reported at the end of it (above), so what is
    // counted is a frame rather than whatever a threshold happened to catch.
    // Only when frames are slow enough for the answer to matter, and no more
    // often than once every ten seconds: an instruction counted costs up to
    // twice one that is not, and thirteen times one of the JIT's, so a long
    // frame is counted by samples (kFrameProfileWhole in interpreter.cpp);
    // and a diagnostic that is on for ever is a measurement of itself. Not at
    // the present that ended one, which is a frame of the profile's own
    // making.
    //
    // IOS32_FRAMEPROF_MS lowers the quarter of a second, to see where an
    // ordinary frame goes: a guest at thirty frames a second never has a
    // frame that slow in a song, and the frames that were are loading frames,
    // which are not the ones a stand-in would be for. Still once in ten
    // seconds, whatever it is set to.
    static const double frame_profile_after = [] {
        const char* v = getenv("IOS32_FRAMEPROF_MS");
        const double ms = v && *v ? strtod(v, nullptr) : 250.0;
        return (ms > 0.0 ? ms : 250.0) / 1000.0;
    }();
    if (current_ && !profile_ended && dt >= frame_profile_after &&
        now - last_frame_profile_ >= 10.0) {
        last_frame_profile_ = now;
        frame_profile_armed_ = true;
        armFrameProfile(current_);
    }
}

// ---- The CPU census: which host thread spent the processor
//
// The launcher's readout (ios32/SystemInfo.swift) is the process's CPU time
// over the wall clock, one number, and the log's other numbers are guest
// instructions. Between them is a question neither answers. A guest could read
// about sixty per cent of a core with the JIT and forty interpreted, while
// its log said the JIT had run 93.9% of the guest's instructions inside
// blocks and the harness says a block costs a third of what the interpreter
// does: nothing said which host thread had spent the difference -- a guest
// thread, the main thread in the bridge, the audio unit's, a queue of
// Metal's.
//
// So the process is asked, every ten seconds, beside the progress line:
// task_threads for the threads there are, THREAD_BASIC_INFO for what each has
// spent, THREAD_IDENTIFIER_INFO for a number that is the thread's for the
// life of the system, so that one census is taken from the next by thread. A
// thread new since the last counts from nothing, and one that has gone since
// is not owed: the line's total is of the threads there are, which is why it
// can read under the readout's by what the threads that ended had spent.
//
// A thread is named by what this side knows -- the main thread, a guest
// thread's slot and its start routine, a callback's context -- and otherwise
// by the name its pthread was given or the label of the queue it is
// draining.
//
// It costs a few hundred system calls every ten seconds. It runs on the
// stall watch's thread, which is nobody's but the watch's; it takes one
// mutex, its own, which nothing else takes; and what it reads of threads_ it
// reads as the heartbeat does, unsynchronised, a slot's number and two words
// of it.
//
// And a share of the processor is time, not work. The system runs a light
// thread on the efficiency cores or at a lower clock, and the same work then
// takes more of a core: two runs of one scene can read 58% and 44% and have
// done the same. So the line ends with what the process did over the same
// window, from two calls more: task_inspect's TASK_INSPECT_BASIC_COUNTS for
// instructions retired and cycles, and task_info's TASK_POWER_INFO_V2 for
// its CPU time, how much of that was on the performance cores (task_ptime)
// and the energy the processor was billed for it (task_energy, nanojoules).
// They are the process's: there is no public call that gives a thread's.
constexpr double kCpuCensusEvery = 10.0;
constexpr size_t kCpuCensusNamed = 8;

// The main thread's number, taken where only the main thread runs: before
// main.
static const uint64_t g_main_thread_id = [] {
    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);
    return tid;
}();

// What the last census found: each thread's number and the seconds it had
// spent, and when that was. The process's, as the threads are -- a session's
// end is not theirs -- and under a mutex of its own, for the probe that takes
// a census from a thread that is not the watch's.
struct CpuCensusThread {
    uint64_t id = 0;
    double user = 0.0, system = 0.0;
};
static std::mutex g_cpu_census_mutex;
static std::vector<CpuCensusThread> g_cpu_census_last;
static std::chrono::steady_clock::time_point g_cpu_census_at;
static bool g_cpu_census_taken = false;

// What the process had done by a census, as far as it was told. All of it
// counts up from the process's start and includes threads that have ended.
struct CpuCensusCounts {
    // TASK_INSPECT_BASIC_COUNTS answered: instructions retired and cycles,
    // in user and kernel mode both.
    bool counted = false;
    uint64_t instructions = 0, cycles = 0;
    // TASK_POWER_INFO_V2 answered: the process's CPU time (total_user and
    // total_system) in mach_absolute_time's units.
    bool powered = false;
    uint64_t time = 0;
    // ...and at its full size: how much of that time was on the performance
    // cores, in the same units (task_ptime).
    bool performance_told = false;
    uint64_t performance = 0;
    // ...and on arm64: nanojoules of the processor's (task_energy). Nought
    // from a system that does not count it.
    uint64_t energy = 0;
};
static CpuCensusCounts g_cpu_census_counts;
// A call that was refused is said once and not made again.
static bool g_cpu_counts_refused = false;
static bool g_cpu_power_refused = false;

// The two calls. Under g_cpu_census_mutex, as everything of the census is.
static CpuCensusCounts cpuCensusCountsNow() {
    CpuCensusCounts now;
    if (!g_cpu_counts_refused) {
        task_inspect_basic_counts_data_t counts = {};
        mach_msg_type_number_t n = TASK_INSPECT_BASIC_COUNTS_COUNT;
        const kern_return_t kr = task_inspect(mach_task_self(), TASK_INSPECT_BASIC_COUNTS,
                                              reinterpret_cast<task_inspect_info_t>(&counts), &n);
        if (kr != KERN_SUCCESS || n < TASK_INSPECT_BASIC_COUNTS_COUNT) {
            g_cpu_counts_refused = true;
            NSLog(@"ios32: cpu: task_inspect(TASK_INSPECT_BASIC_COUNTS) answered %d (%s): the census says no "
                  @"instructions and no cycles",
                  kr, mach_error_string(kr));
        } else {
            now.counted = true;
            now.instructions = counts.instructions;
            now.cycles = counts.cycles;
        }
    }
    if (!g_cpu_power_refused) {
        task_power_info_v2_data_t power = {};
        mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
        const kern_return_t kr =
            task_info(mach_task_self(), TASK_POWER_INFO_V2, reinterpret_cast<task_info_t>(&power), &n);
        if (kr != KERN_SUCCESS || n < TASK_POWER_INFO_V2_COUNT_OLD) {
            g_cpu_power_refused = true;
            NSLog(@"ios32: cpu: task_info(TASK_POWER_INFO_V2) answered %d (%s): the census says no clock, no "
                  @"performance cores and no energy",
                  kr, mach_error_string(kr));
        } else {
            now.powered = true;
            now.time = power.cpu_energy.total_user + power.cpu_energy.total_system;
            now.performance_told = n >= TASK_POWER_INFO_V2_COUNT;
            now.performance = power.task_ptime;
#if defined(__arm__) || defined(__arm64__)
            now.energy = power.task_energy;
#endif
        }
    }
    return now;
}

// What the process did between two censuses `over` seconds apart, as the end
// of the line: each part only if it was told at both.
static std::string cpuCensusCountsSince(const CpuCensusCounts& was, const CpuCensusCounts& now, double over) {
    std::string said;
    char text[160];
    auto add = [&](const char* part) {
        said += said.empty() ? "; the process: " : ", ";
        said += part;
    };
    const bool counted = was.counted && now.counted && now.instructions >= was.instructions && now.cycles >= was.cycles;
    const bool powered = was.powered && now.powered && now.time >= was.time;
    const double cycles = counted ? double(now.cycles - was.cycles) : 0.0;
    if (counted) {
        const double instructions = double(now.instructions - was.instructions);
        snprintf(text, sizeof text, "%.1f M instructions and %.1f M cycles a second", instructions / over * 1e-6,
                 cycles / over * 1e-6);
        add(text);
        if (cycles > 0.0) {
            snprintf(text, sizeof text, "%.2f instructions a cycle", instructions / cycles);
            add(text);
        }
    }
    if (powered && now.time > was.time) {
        static const mach_timebase_info_data_t timebase = [] {
            mach_timebase_info_data_t t = {1, 1};
            mach_timebase_info(&t);
            return t;
        }();
        const double ticks = double(now.time - was.time);
        const double seconds = ticks * double(timebase.numer) / double(timebase.denom) * 1e-9;
        // Cycles over the time the process was on a core: the clock it ran
        // at, averaged over that time.
        if (counted && seconds > 0.0) {
            snprintf(text, sizeof text, "%.2f GHz over its CPU time", cycles / seconds * 1e-9);
            add(text);
        }
        if (was.performance_told && now.performance_told && now.performance >= was.performance) {
            snprintf(text, sizeof text, "%.1f%% of that time on the performance cores",
                     std::min(100.0, double(now.performance - was.performance) * 100.0 / ticks));
            add(text);
        }
    }
    if (powered && now.energy != 0 && now.energy >= was.energy) {
        // Nanojoules over seconds, as milliwatts.
        snprintf(text, sizeof text, "%.1f mW", double(now.energy - was.energy) / over * 1e-6);
        add(text);
    }
    return said;
}

// Bytes of this process read without trusting the address: the read is the
// kernel's, and a page that has gone is an error and not a fault. What is
// read this way belongs to a thread that is running while it is read.
static bool readOwnMemory(uint64_t at, void* into, size_t n) {
    vm_size_t got = 0;
    return at != 0 &&
           vm_read_overwrite(mach_task_self(), static_cast<vm_address_t>(at), n,
                             reinterpret_cast<vm_address_t>(into), &got) == KERN_SUCCESS &&
           got == n;
}

// A name as it may go in a log line: what is printable of it, up to its end.
static std::string printableName(const char* text, size_t n) {
    std::string name;
    for (size_t i = 0; i < n && text[i]; ++i) {
        const unsigned char c = static_cast<unsigned char>(text[i]);
        if (c < 0x20 || c > 0x7e) break;
        name += static_cast<char>(c);
    }
    return name;
}

// The label of the queue a thread is draining, from the address
// THREAD_IDENTIFIER_INFO gives: the thread's slot for its current queue.
// Both the slot and the queue are another thread's and may be gone by the
// time they are read, so the slot, the queue's first word and the label's
// bytes are each read through the kernel.
static std::string queueLabelAt(uint64_t slot) {
    uint64_t queue = 0, first = 0;
    if (!readOwnMemory(slot, &queue, sizeof queue) || !queue) return {};
    if (!readOwnMemory(queue, &first, sizeof first)) return {};
    const char* label = dispatch_queue_get_label((__bridge dispatch_queue_t)(void*)queue);
    if (!label) return {};
    char text[64] = {};
    const uint64_t at = reinterpret_cast<uint64_t>(label);
    // To the end of the label's page, and into the next only if the label
    // goes there.
    const size_t here = std::min<size_t>(sizeof text - 1, vm_page_size - (at & (vm_page_size - 1)));
    if (!readOwnMemory(at, text, here)) return {};
    if (here < sizeof text - 1 && !memchr(text, 0, here) &&
        !readOwnMemory(at + here, text + here, sizeof text - 1 - here))
        text[here] = 0;
    return printableName(text, sizeof text - 1);
}

std::string ObjCBridge::cpuCensusNameOf(uint64_t thread_id, uint32_t port, uint64_t queue_slot) const {
    // What the host knows it by.
    std::string host;
    char text[64] = {};
    if (pthread_t pthread = pthread_from_mach_thread_np(port)) {
        if (pthread_getname_np(pthread, text, sizeof text) == 0) host = printableName(text, sizeof text - 1);
    }
    if (host.empty()) host = queueLabelAt(queue_slot);
    if (thread_id == g_main_thread_id) return "main";
    // What this side knows it by: a slot of threads_ whose host thread it
    // is. The slots do not move (threads_ is reserved), and host_thread is
    // written by the thread itself.
    const size_t slots = threads_.size();
    for (size_t i = 0; i < slots; ++i) {
        const GuestThread& t = threads_[i];
        if (t.host_thread != thread_id) continue;
        char said[160];
        if (!t.adopted) {
            snprintf(said, sizeof said, "guest thread %zu (%#x)", i, t.start);
        } else {
            snprintf(said, sizeof said, "%s context %zu%s%s%s",
                     t.thread_body ? "a thread body's" : "a callback's", i, host.empty() ? "" : " (",
                     host.c_str(), host.empty() ? "" : ")");
        }
        return said;
    }
    if (!host.empty()) return host;
    snprintf(text, sizeof text, "thread %llu", (unsigned long long)thread_id);
    return text;
}

std::string ObjCBridge::cpuCensus() const {
    std::lock_guard<std::mutex> lock(g_cpu_census_mutex);
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) return {};
    const auto now = std::chrono::steady_clock::now();
    const CpuCensusCounts counts = cpuCensusCountsNow();
    struct Seen {
        CpuCensusThread at;
        double user = 0.0, system = 0.0;  // since the last census
        uint64_t queue_slot = 0;
        thread_act_t port = MACH_PORT_NULL;
    };
    std::vector<Seen> seen;
    seen.reserve(count);
    auto seconds = [](const time_value_t& t) { return double(t.seconds) + double(t.microseconds) * 1e-6; };
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        thread_basic_info_data_t basic;
        thread_identifier_info_data_t ident;
        mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
        // A thread that ended between the list and the question answers
        // neither, and is not in the census.
        if (thread_info(threads[i], THREAD_BASIC_INFO, reinterpret_cast<thread_info_t>(&basic), &n) != KERN_SUCCESS)
            continue;
        n = THREAD_IDENTIFIER_INFO_COUNT;
        if (thread_info(threads[i], THREAD_IDENTIFIER_INFO, reinterpret_cast<thread_info_t>(&ident), &n) !=
            KERN_SUCCESS)
            continue;
        Seen s;
        s.at.id = ident.thread_id;
        s.at.user = seconds(basic.user_time);
        s.at.system = seconds(basic.system_time);
        s.queue_slot = ident.dispatch_qaddr;
        s.port = threads[i];
        seen.push_back(s);
    }
    std::sort(seen.begin(), seen.end(), [](const Seen& a, const Seen& b) { return a.at.id < b.at.id; });
    // Each thread's spending since the last census: all of it for a thread
    // that was not there then.
    double user = 0.0, system = 0.0;
    for (Seen& s : seen) {
        const auto was = std::lower_bound(
            g_cpu_census_last.begin(), g_cpu_census_last.end(), s.at.id,
            [](const CpuCensusThread& t, uint64_t id) { return t.id < id; });
        const bool known = was != g_cpu_census_last.end() && was->id == s.at.id;
        s.user = std::max(0.0, s.at.user - (known ? was->user : 0.0));
        s.system = std::max(0.0, s.at.system - (known ? was->system : 0.0));
        user += s.user;
        system += s.system;
    }
    const bool first = !g_cpu_census_taken;
    const double over = first ? 0.0 : std::chrono::duration<double>(now - g_cpu_census_at).count();
    std::string line;
    if (!first && over > 0.0) {
        std::vector<const Seen*> busiest;
        busiest.reserve(seen.size());
        for (const Seen& s : seen) busiest.push_back(&s);
        std::sort(busiest.begin(), busiest.end(), [](const Seen* a, const Seen* b) {
            return a->user + a->system > b->user + b->system;
        });
        const double scale = 100.0 / over;
        char text[256];
        snprintf(text, sizeof text,
                 "ios32: cpu: %.1f%% of a core over the last %.1f s (user %.1f, system %.1f); by thread: ",
                 (user + system) * scale, over, user * scale, system * scale);
        line = text;
        // The busiest, by name, down to a twentieth of a per cent; the rest
        // as one number.
        size_t named = 0;
        double rest = user + system;
        for (const Seen* s : busiest) {
            const double share = (s->user + s->system) * scale;
            if (named == kCpuCensusNamed || share < 0.05) break;
            snprintf(text, sizeof text, "%s%s %.1f", named ? ", " : "",
                     cpuCensusNameOf(s->at.id, s->port, s->queue_slot).c_str(), share);
            line += text;
            rest -= s->user + s->system;
            ++named;
        }
        snprintf(text, sizeof text, "%s(the %zu busiest of %zu threads; the rest %.1f)", named ? " " : "none ",
                 named, seen.size(), std::max(0.0, rest) * scale);
        line += text;
        line += cpuCensusCountsSince(g_cpu_census_counts, counts, over);
    }
    g_cpu_census_last.clear();
    for (const Seen& s : seen) g_cpu_census_last.push_back(s.at);
    g_cpu_census_counts = counts;
    g_cpu_census_at = now;
    g_cpu_census_taken = true;
    // task_threads gave a right to each thread and the memory the list is
    // in, and both are this process's until it gives them back.
    for (mach_msg_type_number_t i = 0; i < count; ++i) mach_port_deallocate(mach_task_self(), threads[i]);
    vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(threads), count * sizeof(thread_act_t));
    return line;
}

void ObjCBridge::logCpuCensus() const {
    const std::string line = cpuCensus();
    if (!line.empty()) NSLog(@"%s", line.c_str());
}

void ObjCBridge::logProgress(uint64_t callbacks) const {
    g_last_progress_at.store(CFAbsoluteTimeGetCurrent(),
                             std::memory_order_relaxed);
    size_t live = 0;
    for (const GuestThread& t : threads_) live += t.done ? 0 : 1;
    // Every instruction the guest ran, not just the ones a callback ran.
    // guest_steps_ is incremented in one place -- callGuest, over the nested
    // interpreter -- so on its own it cannot see a worker thread, and each
    // worker keeps its own count in its own Interpreter. Printed apart, they
    // read as a guest doing nothing: through a guest's play this line said 4.2
    // million steps a second while a movie decoder on a thread of its own was
    // doing forty-three million. The per-thread heartbeat had the real number
    // and this one, which is the line anybody reads first, contradicted it.
    // Including the slots' previous occupants -- see retired_thread_steps_.
    // Without it this number goes down whenever a thread slot is recycled.
    uint64_t steps = guest_steps_ + retired_thread_steps_;
    for (const GuestThread& t : threads_) steps += t.stepsSoFar();
    NSLog(@"ios32: %llu callbacks, %llu messages, %llu guest steps, %llu GL calls, "
           "%zu handles, %llu pumps, %zu/%zu threads live, heap %u/%u, "
           // The malloc arena above is this session's and starts again with
           // it; the object heap is the process's and never goes back, so it
           // is the one number here that carries over from the app before.
           "objects %u/%u, "
           "gl %llu al %llu audio %llu, compiled entries %llu, "
           "double frees %llu, stray frees %llu, handles outlived %llu, "
           "used after %llu, is-a-class asked %llu answered from the runtime %llu",
          (unsigned long long)callbacks, (unsigned long long)messages_,
          (unsigned long long)steps, (unsigned long long)gles_.calls(),
          objects_.size(), (unsigned long long)pumps_, live, threads_.size(),
          libc_.heap().used(), libc_.heap().capacity(),
          heapUsed(), kGuestHeapSize,
          (unsigned long long)gles_.calls(), (unsigned long long)al_.calls(),
          (unsigned long long)audio_.calls(), (unsigned long long)recompilerEntries(),
          (unsigned long long)libc_.heap().doubleFrees(),
          (unsigned long long)libc_.heap().strayFrees(),
          (unsigned long long)handles_outlived_,
          (unsigned long long)handles_used_after_,
          (unsigned long long)g_class_asks.load(std::memory_order_relaxed),
          (unsigned long long)g_class_rebuilds.load(std::memory_order_relaxed));
    if (off_main_calls_) {
        // How much of this app's guest code a framework runs for it.
        NSLog(@"ios32: %llu callbacks arrived on a framework's own thread",
              (unsigned long long)off_main_calls_);
    }
    if (const uint64_t n = callback_adoptions_.load(std::memory_order_relaxed)) {
        // What the change did. The middle number is the one that says the
        // pool was too small -- those entries fell back to the borrow -- and
        // the last is the one that would say the wait was the wrong answer.
        // The second is thread bodies that found the pool full and were
        // given a slot of the guest's threads' instead.
        NSLog(@"ios32: %llu callbacks ran on a context of their own (%llu of "
              @"them thread bodies in a slot of the guest's threads'), %llu could "
              @"not (every slot live), %llu waited for a guest mutex, %llu of "
              @"those took it",
              (unsigned long long)n,
              (unsigned long long)callback_adoptions_lent_.load(
                  std::memory_order_relaxed),
              (unsigned long long)callback_adoptions_full_.load(
                  std::memory_order_relaxed),
              (unsigned long long)callback_mutex_waits_.load(
                  std::memory_order_relaxed),
              (unsigned long long)callback_mutex_seized_.load(
                  std::memory_order_relaxed));
    }
    if (const uint64_t n = callback_parks_.load(std::memory_order_relaxed)) {
        NSLog(@"ios32: %llu waits inside a call parked a context with a host "
              @"thread of its own, the turn lent for each",
              (unsigned long long)n);
    }
    if (const uint64_t entries = borrowed_entries_.load(std::memory_order_relaxed)) {
        // What the probe came to find out, in the order the argument runs.
        // The last number is the only one that is a defect: a guest asked to
        // enter a critical section, was told it was already inside it, and was
        // not. Zero there with the first three large says the borrow is real
        // and never once collided, which is an answer -- and the reason to
        // leave contextId() alone rather than bind an identity that turns a
        // race nobody runs into a wait that can hang.
        NSLog(@"ios32: %llu entries on %llu host threads borrowed the main "
              @"context's identity, took %llu guest mutexes, and entered "
              @"%llu section they had not taken",
              (unsigned long long)entries,
              (unsigned long long)borrowed_threads_.load(std::memory_order_relaxed),
              (unsigned long long)borrowed_takes_.load(std::memory_order_relaxed),
              (unsigned long long)borrowed_false_recursions_.load(
                  std::memory_order_relaxed));
    }
    if (off_main_declined_ || main_declined_) {
        // The ones that cost something: a callback the guest never got. Said
        // as two numbers because they mean opposite things. A framework's
        // thread refused is the guest busy with its own frame, which is the
        // case the bound was put there for; the main thread refused is the
        // guest busy on somebody else's thread, and the frame is what was
        // thrown away.
        NSLog(@"ios32: %llu callbacks declined on a framework's own thread, "
              @"%llu on the main thread, %llu of them without waiting because "
              @"the same holder had already refused one",
              (unsigned long long)off_main_declined_,
              (unsigned long long)main_declined_,
              (unsigned long long)turn_declined_fast_);
    }
    if (const uint64_t thrown = libc_.throws()) {
        // Twenty thousand a second is not an app doing what it was written to
        // do, and the trap histogram cannot say which twenty thousand. The
        // frames are the other half: a search calls the guest's personality
        // routine once per frame, so a deep chain makes one throw expensive
        // on its own. See LibcBridge::noteThrow.
        std::string kinds;
        const LibcBridge::ThrowKind* k = libc_.throwKinds();
        for (unsigned i = 0; i < LibcBridge::kThrowKinds && k[i].n; ++i) {
            // The Itanium type_info is a vtable pointer and then the name, so
            // the name is the second word. Read here and not at the throw.
            const uint32_t np = memory_.regionEnd(k[i].tinfo) >=
                                        static_cast<uint64_t>(k[i].tinfo) + 8
                                    ? memory_.read<uint32_t>(k[i].tinfo + 4)
                                    : 0;
            std::string name = np ? guestString(np) : std::string();
            if (name.empty()) name = "?";
            if (name.size() > 60) name.resize(60);
            char one[128];
            snprintf(one, sizeof one, "%s%s x%llu", kinds.empty() ? "" : ", ",
                     name.c_str(), (unsigned long long)k[i].n);
            kinds += one;
        }
        NSLog(@"ios32: %llu exceptions thrown, %llu frames searched (%.1f a "
              @"throw): %s",
              (unsigned long long)thrown,
              (unsigned long long)libc_.unwindFrames(),
              thrown ? double(libc_.unwindFrames()) / double(thrown) : 0.0,
              kinds.c_str());
    }
    if (ios32_standins_registered()) {
        // Whenever anything was registered, and the count included when it is
        // zero -- which is the number that says a stand-in is not working.
        // Silence here is what the first version of this produced for a whole
        // session. See ios32/standins.h.
        NSLog(@"ios32: stbi_zlib_decode answered %llu times, %llu bytes out",
              (unsigned long long)ios32_standin_calls(
                  uint32_t(StandinId::StbiZlibDecodeMallocGuesssize)),
              (unsigned long long)ios32_standin_bytes(
                  uint32_t(StandinId::StbiZlibDecodeMallocGuesssize)));
        // The cascade, counted in nodes rather than bytes: what it answers is
        // one walk of a tree, and the walks are what the time was going on.
        // A call count that is zero beside a registration is the whole of what
        // this report exists to say -- and this stand-in has a second way of
        // answering zero that the other has not, because it declines outright
        // on a build whose code it does not recognise. That decline says so on
        // its own line, once, the first time the function is reached.
        NSLog(@"ios32: icvEvalHidHaarClassifier answered %llu times, %llu nodes "
              @"walked",
              (unsigned long long)ios32_standin_calls(
                  uint32_t(StandinId::IcvEvalHidHaarClassifier)),
              (unsigned long long)ios32_standin_bytes(
                  uint32_t(StandinId::IcvEvalHidHaarClassifier)));
        // The resample, counted in scanlines. It is the one matched by the
        // hash of its own code rather than by a name, so a count of zero here
        // beside a registration says the image carries the entry and the
        // function is never called -- which is a different thing from the
        // image not carrying it, and the boot line says which.
        NSLog(@"ios32: the row resample answered %llu times, %llu rows",
              (unsigned long long)ios32_standin_calls(
                  uint32_t(StandinId::BilinearRowResample)),
              (unsigned long long)ios32_standin_bytes(
                  uint32_t(StandinId::BilinearRowResample)));
        // The plane test, counted in planes: matched by its hash as the
        // resample is, and called with a handful of planes a box, so the
        // second number over the first is how many a call tested.
        NSLog(@"ios32: the plane test answered %llu times, %llu planes",
              (unsigned long long)ios32_standin_calls(
                  uint32_t(StandinId::IntersectAabbPlaneBounds)),
              (unsigned long long)ios32_standin_bytes(
                  uint32_t(StandinId::IntersectAabbPlaneBounds)));
        // The hash lookup, counted in buckets looked at: a lookup that finds
        // its key or the empty one in the first looks at one, so the second
        // number over the first is how crowded the table was. A lookup of an
        // empty table looks at none.
        NSLog(@"ios32: the hash lookup answered %llu times, %llu buckets",
              (unsigned long long)ios32_standin_calls(
                  uint32_t(StandinId::DenseHashFindInt)),
              (unsigned long long)ios32_standin_bytes(
                  uint32_t(StandinId::DenseHashFindInt)));
    }
    if (rt_handoffs_ || rt_waits_ || rt_expiries_) {
        // Not a fault either, and worth knowing: this guest has threads at a
        // real-time priority and was linked for one core, so the contexts
        // below them stood aside as that core's scheduler made them. The
        // last number is the one to read: a wait that ran out its cap is a
        // real-time thread that did not stop, and the guest went on beside
        // it as it never could have on the device. See rtWait.
        NSLog(@"ios32: real-time threads: %llu hand-overs to one just woken, "
              @"%llu waits for one still running, %llu of them out of time",
              (unsigned long long)rt_handoffs_, (unsigned long long)rt_waits_,
              (unsigned long long)rt_expiries_);
    }
    if (sem_open_refusals_) {
        // Expected, not a fault: the caller answers a refusal by choosing
        // another name. It is here because a caller that does not answer it
        // hangs, and then this number is the first thing to look at.
        NSLog(@"ios32: %llu sem_opens refused; the name was already taken",
              (unsigned long long)sem_open_refusals_);
    }
    if (main_waits_given_up_) {
        // Not expected, and only the first eight say what for. A caller that
        // never reads the answer -- FMOD's file double-buffer takes its lock
        // through FMOD_OS_Semaphore_Wait and does not (File::flip,
        // File::checkBufferedStatus) -- then has a lock it never took, and
        // nothing downstream can tell.
        NSLog(@"ios32: %llu waits for another thread given up on the main context",
              (unsigned long long)main_waits_given_up_);
    }
    if (idle_pumps_skipped_) {
        // Each one is an overlap that used to happen. Before idlePump took the
        // turn this number did not exist and the overlap was the crash.
        NSLog(@"ios32: %llu idle pumps yielded to a framework's thread",
              (unsigned long long)idle_pumps_skipped_);
    }
    if (guest_turns_handed_over_) {
        // Climbing without end is a wait the handover is not resolving: the
        // callback that gets in is not the one that would signal. Zero with a
        // declined callback in the log is the opposite -- the wait is not one
        // of the ones that hands the turn over.
        NSLog(@"ios32: %llu turns handed to a framework's thread from a wait",
              (unsigned long long)guest_turns_handed_over_);
    }
    if (guest_waits_) {
        // The size of the spin, and how much of it this side answered with
        // anything. A guest that sleeps to pace itself makes a handful of
        // these a second; one spinning on a lock makes millions, and that is
        // the difference this line exists to show.
        NSLog(@"ios32: %llu guest sleeps and yields, %llu of them pumped",
              (unsigned long long)guest_waits_,
              (unsigned long long)guest_waits_pumped_);
    }
    if (main_sleeps_waited_) {
        // The main context's own sleeps of a millisecond or more, which are
        // waited out rather than answered at once; see waitOutMainSleep.
        NSLog(@"ios32: %llu sleeps of the main context waited out, %llu of them "
              @"ended early by something to run",
              (unsigned long long)main_sleeps_waited_,
              (unsigned long long)main_sleeps_cut_short_);
    }
    if (guest_turns_yielded_) {
        // A wait the main context could only spin on, spent asleep instead.
        // Climbing steadily is the guest parked on something a host thread
        // owes it and costing nothing while it waits; a large number reached
        // in a moment and then still is one such wait that has since been
        // answered. Zero with a spin in the log is a wait whose signaller this
        // context could have run, which the yield deliberately leaves alone.
        NSLog(@"ios32: %llu spins on the main context slept through",
              (unsigned long long)guest_turns_yielded_);
    }
    if (guest_turn_offers_ || guest_turn_offers_declined_) {
        // How often a callback that was going to run for a while stood aside.
        // The number itself is uninteresting; what it answers is whether a
        // declined drawView: in the same log happened because the yield point
        // was never reached -- zero here -- or in spite of it. The refusals
        // are the second half of that question: a large share of them is a
        // guest holding one of its own mutexes across the whole of a decode,
        // which no amount of offering will get past.
        NSLog(@"ios32: %llu turns offered mid-callback, %llu refused as unsafe "
              @"(%llu mid-pump, %llu inside a guest mutex, deepest %u); %llu lent "
              @"from inside one to waiters of their own, %llu by a context of its "
              @"own; the main context holds %u now",
              (unsigned long long)guest_turn_offers_,
              (unsigned long long)guest_turn_offers_declined_,
              (unsigned long long)guest_turn_offers_pumping_,
              (unsigned long long)guest_turn_offers_locked_,
              guest_turn_offers_depth_,
              (unsigned long long)guest_turn_offers_lent_locked_,
              (unsigned long long)guest_turn_offers_lent_own_,
              main_locks_.load(std::memory_order_relaxed));
        NSLog(@"ios32:   the held count was wrong %llu times, by %llu in "
              @"total; the last scan counted %u against a claimed %u, with %u "
              @"in the overflow map; see correctHeldCount",
              (unsigned long long)held_count_corrections_,
              (unsigned long long)held_count_corrected_by_,
              held_count_last_real_, held_count_last_said_,
              held_count_overflow_);
        NSLog(@"ios32:   lock count moves: fast +%llu/-%llu, slow +%llu/-%llu, "
              @"waited +%llu, hosted +%llu, takeover +%llu, forgotten -%llu",
              (unsigned long long)lock_moves_[kLockFastTake],
              (unsigned long long)lock_moves_[kLockFastDrop],
              (unsigned long long)lock_moves_[kLockSlowTake],
              (unsigned long long)lock_moves_[kLockSlowDrop],
              (unsigned long long)lock_moves_[kLockWaited],
              (unsigned long long)lock_moves_[kLockHosted],
              (unsigned long long)lock_moves_[kLockTakeover],
              (unsigned long long)lock_moves_[kLockForget]);
        if (const uint64_t polls =
                mutex_poll_yields_.load(std::memory_order_relaxed)) {
            // Climbing steadily is a guest polling a trylock across something
            // long -- a scene load -- and being made to let the bridge go for
            // it. Zero on a run that is nevertheless slow says the poll is
            // somewhere else. See kTryPollGrace.
            NSLog(@"ios32:   %llu failed trylocks answered late, to let the "
                  @"holder run", (unsigned long long)polls);
        }
        // Only when the switch is on, because with it off every one of these
        // is zero by construction and a line of zeroes says nothing.
        if (machThreadsHonest()) {
            NSLog(@"ios32:   Mach: %llu thread lists, %llu asked about, %llu "
                  @"stopped (%llu refused), %llu read (%llu refused)",
                  (unsigned long long)mach_lists_,
                  (unsigned long long)mach_asks_,
                  (unsigned long long)mach_stops_,
                  (unsigned long long)mach_stops_refused_,
                  (unsigned long long)mach_reads_,
                  (unsigned long long)mach_reads_refused_);
        }
    }
    if (turn_regains_) {
        // A worst case in the tens of milliseconds is a busy frame loop and
        // costs the lending thread nothing it will not make back. One in
        // seconds is a run-loop thread that was not running its run loop for
        // that long, and every callback due on it was late by the same amount.
        NSLog(@"ios32: %llu lent turns taken back, worst wait %.0f ms",
              (unsigned long long)turn_regains_, turn_regain_worst_ * 1000.0);
    }
    if (camera_frames_ || queue_blocks_run_) {
        // Frames arriving and frames run apart is the whole diagnosis for a
        // black AR screen: equal means the guest is keeping up, dropped
        // climbing means it is not, and run stuck at zero means the delegate
        // is never reached at all.
        NSLog(@"ios32: camera: %llu frames in, %llu run, %llu dropped, "
              @"%llu pixel copies (%llu MB); %llu queued blocks run",
              (unsigned long long)camera_frames_,
              (unsigned long long)camera_frames_run_,
              (unsigned long long)camera_frames_dropped_,
              (unsigned long long)libc_.pixelCopies(),
              (unsigned long long)(libc_.pixelBytesCopied() >> 20),
              (unsigned long long)queue_blocks_run_);
    }
#if TARGET_OS_IPHONE
    // What became of a film the guest started, outside the message trace and
    // outside the renderer's own line -- an app that plays through AVPlayer
    // draws no frames and uploads no textures, so neither of those says
    // anything about it. `[AVPlayer play]` is the last thing this side sees of
    // a guest's splash, and after it three different faults look identical from
    // the guest: rate 0 is a film that never started, an item status of 2 with
    // an error is one that could not be read, and a running film with no layer
    // on a window anybody can see is one playing where nobody is looking.
    for (void* p : guest_players_) {
        id player = (id)p;
        if (![player isKindOfClass:[AVPlayer class]]) continue;
        AVPlayerItem* item = ((AVPlayer*)player).currentItem;
        AVPlayerLayer* layer = nil;
        UIWindow* on = nil;
        // The guest's own windows first, then the whole scene: a view
        // controller the guest handed to UIKit is shown in a window it never
        // made and would otherwise read as having no layer at all.
        NSMutableArray<UIWindow*>* look = [NSMutableArray array];
        for (void* w : guest_windows_) [look addObject:(UIWindow*)w];
        for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class])
                [look addObjectsFromArray:((UIWindowScene*)scene).windows];
        }
        for (UIWindow* w in look) {
            layer = layerShowing(w.layer, player);
            if (layer) { on = w; break; }
        }
        NSError* err = item.error;
        // What the guest actually named, and whether this process can still
        // read it -- the two halves a refusal is diagnosed by, and neither is
        // in the line below. AVFoundation decodes in a helper, so a file this
        // side opens while the item reports Cocoa 257 is not a file permission
        // at all: it is the extension the helper was granted, issued for a
        // path and cached under it. Only on a failure, so a film that plays
        // costs nothing.
        if (item.status == AVPlayerItemStatusFailed) {
            NSURL* url = [item.asset isKindOfClass:AVURLAsset.class]
                             ? ((AVURLAsset*)item.asset).URL
                             : nil;
            NSLog(@"ios32: movie: failed on %@; this process reads it %s",
                  url.absoluteString ?: @"an asset with no URL",
                  !url.isFileURL ? "n/a, not a file"
                                 : [NSFileManager.defaultManager
                                       isReadableFileAtPath:url.path]
                                       ? "yes"
                                       : "no");
        }
        if (!layer) {
            NSLog(@"ios32: movie: rate %.2f status %ld item %s status %ld "
                  @"error %s; on no layer anywhere",
                  ((AVPlayer*)player).rate, (long)((AVPlayer*)player).status,
                  item ? "yes" : "nil", (long)item.status,
                  err ? err.localizedDescription.UTF8String : "none");
            continue;
        }
        // In the window's own coordinates, because the layer's frame is in its
        // superlayer's and the guest lays out against the 320x480 fiction --
        // the question here is where on the display the picture landed.
        CGRect r = [layer convertRect:layer.bounds toLayer:on.layer];
        CGRect f = on.frame;
        NSLog(@"ios32: movie: rate %.2f status %ld item %s status %ld error %s; "
              @"%s %.0f,%.0f %.0fx%.0f in window %.0f,%.0f %.0fx%.0f%s "
              @"listed %s ready %s alpha %.2f",
              ((AVPlayer*)player).rate, (long)((AVPlayer*)player).status,
              item ? "yes" : "nil", (long)item.status,
              err ? err.localizedDescription.UTF8String : "none",
              object_getClassName(layer), r.origin.x, r.origin.y,
              r.size.width, r.size.height, f.origin.x, f.origin.y, f.size.width,
              f.size.height, on.hidden ? " HIDDEN" : "",
              on.windowScene && [on.windowScene.windows containsObject:on] ? "yes"
                                                                           : "no",
              layer.readyForDisplay ? "yes" : "no", layer.opacity);
    }
#endif
    if (metalGlActive()) {
        // A pipeline count that keeps climbing means the cache key is too
        // specific and every frame is compiling shaders; draws that stay at
        // zero mean the geometry never reached the GPU at all.
        AudioBridge::RenderStats a = audio_.renderStats();
        NSLog(@"ios32: audio: %llu bytes rendered (%llu non-zero, peak %d), "
              @"%llu played, %llu underruns, %llu railed, %llu player starts",
              (unsigned long long)a.produced, (unsigned long long)a.nonzero,
              a.peak, (unsigned long long)a.consumed,
              (unsigned long long)a.underruns,
              (unsigned long long)a.railed,
              (unsigned long long)player_starts_);
        for (const std::string& line : audio_.rateInputReport())
            NSLog(@"ios32:   audio %s", line.c_str());
        // Only when the guest opened one, because for every app that does not
        // this is three zeroes on every stats line. An AudioQueue's whole
        // failure mode is invisible above: a track that plays what it primed
        // and stops has produced == consumed and no underrun, and the number
        // that says so is how many played buffers were handed back.
        if (a.queue_pumps) {
            NSLog(@"ios32:   audio queues: %llu drains, %llu buffers handed "
                  @"back, %llu orphaned",
                  (unsigned long long)a.queue_pumps,
                  (unsigned long long)a.queue_delivered,
                  (unsigned long long)a.queue_orphaned);
        }
        // Said on a line of its own because it is a different failure from the
        // one above and reads as an alternative to it, not as a detail of it.
        // `underruns` is the ring going short; this is the guest handing over
        // slices with nothing in them, which keeps the ring full and the
        // underrun count at zero while the listener hears the sound cut out.
        // One report was exactly that -- audibly broken gameplay audio against
        // 293 underruns, fewer than the sessions it was compared with.
        // The worst run is the number to read: music is quiet between
        // phrases, so a few silent slices are music, and tens of them together
        // are the complaint.
        // `held` is the other half of that sentence and belongs beside it: an
        // empty slice the ring refused because it still had audio to play is a
        // dropout that did not happen, and a run where that number is large is
        // one where the guest is only just keeping up. See the hold-back in
        // AudioBridge::pumpChannel.
        NSLog(@"ios32:   of %llu slices the guest filled, %llu came back "
              @"silent (%llu held back); %llu of those (%llu slices) "
              @"interrupted audio, worst %llu ms",
              (unsigned long long)a.slices,
              (unsigned long long)a.silent_slices,
              (unsigned long long)a.held,
              (unsigned long long)a.gaps,
              (unsigned long long)a.gap_slices,
              (unsigned long long)a.worst_gap_ms);
        // Slices the pump put off because a guest thread the slice before
        // had woken was still running -- FMOD's mixer, refilling the ring the
        // callback reads from. Asked at once, each of these was a ring of the
        // song mixed over and never heard. See the settle in
        // AudioBridge::pumpChannel.
        if (a.settle_waits || a.settle_lapsed) {
            NSLog(@"ios32:   %llu slices waited for a thread the slice before "
                  @"woke, %llu of them asked a slice's length on without it",
                  (unsigned long long)a.settle_waits,
                  (unsigned long long)a.settle_lapsed);
        }
        // ...and the waits made inside the pump, with the turn lent, which
        // are time the pumping thread -- the main thread, as a rule -- spent
        // not running its frame. See ObjCBridge::settleBeforeSlice.
        if (a.settle_pump_waits) {
            NSLog(@"ios32:   %llu waits in the pump for that thread, %llu ended by "
                  @"its answer, %llu ran out and held waiting off; %.0f ms in all, "
                  @"%.2f ms a wait, worst %.2f ms",
                  (unsigned long long)a.settle_pump_waits,
                  (unsigned long long)a.settle_pump_answered,
                  (unsigned long long)a.settle_pump_holds,
                  a.settle_pump_wait_ms,
                  a.settle_pump_wait_ms / static_cast<double>(a.settle_pump_waits),
                  a.settle_pump_wait_worst_ms);
        }
        // And the failure the line above is blind to, on a line of its own for
        // the same reason: a slice that repeats the one before it is full, so
        // it is not a silent slice, and the ring never goes short, so it is not
        // an underrun. It is the guest's mixer playing its last block again
        // because its decode has not come back -- heard as the music running
        // slow with a seam at every repeat. See reportAudioRepeat for what was
        // running at the first block of each run.
        if (a.repeats) {
            NSLog(@"ios32:   ...and %llu blocks repeated the one before them, "
                  @"in %llu runs",
                  (unsigned long long)a.repeats,
                  (unsigned long long)a.repeat_runs);
        }
        MetalGlStats m = metalGlStats();
        NSLog(@"ios32: metal: %llu frames, %llu draws, %llu pipelines, %llu programs, "
              @"%llu MB vertices, %llu uploads, %llu offscreen passes, "
              @"%llu incomplete binds, %lld command buffers and %lld drawables alive",
              (unsigned long long)m.presents, (unsigned long long)m.draws,
              (unsigned long long)m.pipelines, (unsigned long long)m.programs,
              (unsigned long long)(m.vertex_bytes >> 20),
              (unsigned long long)m.tex_uploads,
              (unsigned long long)m.offscreen_passes,
              (unsigned long long)m.incomplete_binds,
              (long long)m.live_command_buffers, (long long)m.live_drawables);
    }
}

uint32_t ObjCBridge::createThread(uint32_t start, uint32_t arg, uint32_t queue, bool joinable) {
    if (!img_) return 0;
    // A finished thread's slot is reused. The guest does not create threads once
    // and keep them: changing scene tears CRI down and builds it again, five
    // threads at a time, and without recycling the eighth creation is the last
    // one that succeeds. Every later pthread_create then fails silently, which
    // cost the periodic tick that wakes CRI's servers -- so the servers stayed
    // parked on their condition variables, nothing drove the movie player, and
    // the scene never changed.
    size_t slot = threads_.size();
    // Live slots of *this* pool. An adopted one is somebody else's -- a host
    // thread is presenting as that context right now and its identity is what
    // pthread_self answers there -- so it is neither reusable here nor counted
    // against the guest's bound. See kMaxAdoptedContexts.
    size_t live = 0;
    for (size_t i = 0; i < threads_.size(); ++i) {
        // ...unless it is a thread's body that was given its slot out of
        // this pool's room, which is one of the guest's threads while it
        // lasts. See GuestThread::of_guest_room.
        if (threads_[i].adopted) {
            if (threads_[i].of_guest_room) ++live;
            continue;
        }
        if (!threads_[i].done) ++live;
        // Never the slot of the host thread that is asking.
        //
        // `done` and current_thread_ between them describe the *guest* side:
        // which context is running and which has finished. Neither says which
        // host thread is making the call, and a pooled one can be: the reap of
        // the threaded queues runs on whatever thread reaches runQueuedBlocks,
        // and that thread's own slot may already be marked done. Reusing it
        // makes the join below a join on self, which throws
        // std::system_error("Resource deadlock avoided") -- and nothing above
        // createThread catches a C++ exception, so it is std::terminate,
        // abort, and the emulator is gone with no guest anywhere on the stack.
        //
        // It has happened: Flurry's connection delegate deallocs on a queue
        // thread, the dealloc queues more work, and the reap ran on the very
        // thread whose slot had just been retired.
        //
        // And never one whose host thread has not yet left hostedThreadMain.
        // The join below is made inside the section, so it is only safe on a
        // thread that will take nothing of the bridge's again -- and a slot
        // marked done has been seen with its host thread still in a send,
        // waiting to re-enter the bridge after a host call: a connection
        // delegate queued a block, this joined that thread, the thread waited
        // for the section this held, and the main thread stopped for good. A
        // slot like that is passed over and the scan goes on; a fresh slot, or
        // a refusal at the bound, is the worst outcome.
        if (slot == threads_.size() && threads_[i].done &&
            &threads_[i] != current_thread_ &&
            !(threads_[i].host.joinable() &&
              threads_[i].host.get_id() == std::this_thread::get_id())) {
            if (threads_[i].hosted && threads_[i].host.joinable() &&
                threads_[i].exited.load(std::memory_order_acquire) == 0) {
                static uint32_t passed = 0;
                if (++passed <= 10) {
                    NSLog(@"ios32: guest thread %zu is marked done and its host "
                          @"thread has not finished; not reused", i);
                }
                continue;
            }
            slot = i;
        }
    }
    if (slot == threads_.size() && live >= kMaxGuestThreads) return 0;
    if (slot == threads_.size() &&
        threads_.size() >= kMaxGuestThreads + kMaxAdoptedContexts) {
        return 0;
    }
    // A recycled slot that had a host thread has to be waited for before
    // anything in it is written over -- its interpreter and its guest stack
    // are what that thread is running on, and std::thread's own assignment
    // calls terminate() on a joinable target rather than tolerating this.
    //
    // Bounded, and it does not deadlock against the section this call holds:
    // the scan above only offers a slot whose `done` is set, a hosted thread
    // sets `done` inside the section as its last act, and past that point it
    // takes nothing and only returns.
    //
    // Let go of rather than joined. The scan only offers a hosted slot whose
    // thread has left hostedThreadMain, so nothing of the slot's is in use any
    // more -- but the thread has not finished: pthread's exit runs the
    // thread-specific destructors after that, and Foundation's posts
    // NSThreadWillExitNotification from one of them. Where a guest observes it,
    // the observer is a guest method, and the call into it waits for the
    // section this holds while this waits in join() for the thread. Detached,
    // it finishes when it can, through the turn like any framework thread.
    if (slot < threads_.size() && threads_[slot].host.joinable()) {
        threads_[slot].host.detach();
        threads_[slot].hosted = false;
    }

    // Each thread has a stack of its own, and it is the slot's: a region below
    // the main context's stacks holds one per slot of this table, laid out
    // downward the way a device lays its threads' stacks out under the main
    // thread's. See kGuestThreadStackTop for why the order is not a detail.
    //
    // They came out of the malloc arena once, as a real pthread's stack comes
    // from the process's own memory -- but the arena is above the main stack
    // here, and a collector that pairs the main thread's sp with a worker's
    // stack base then scans upward off the end of the main stack. A recycled
    // slot has the stack the slot always had, so nothing is kept or leaked.
    static_assert(kMaxGuestThreads + kMaxAdoptedContexts == kGuestThreadStackSlots,
                  "a stack for every slot of the thread table, and no more: "
                  "see kGuestThreadStackSlots");
    constexpr uint32_t kThreadStack = kGuestThreadStackSize;
    GuestThread t;
    t.stack_base = guestThreadStackBase(static_cast<uint32_t>(slot));
    t.interpreter = std::make_unique<Interpreter>(*img_, memory_, loader_);
    // See Interpreter::setUseRecompiler: a thread has to be suspendable, and
    // compiled code is not.
    t.interpreter->setUseRecompiler(false);
    // ...but a call it makes may run compiled if that call cannot reach the
    // bridge. See Interpreter::setRecompilerInner.
    t.interpreter->setRecompilerInner(true);
    // As the guest gave it: bit 0 names the instruction set, and the image's
    // map only guesses for a function reached through a pointer: a thread can
    // start at an ARM function the sweep read as Thumb.
    t.start = start;
    t.arg = arg;
    t.queue = queue;
    // Which start of the slot this is. The port below is the slot's and is
    // kept, and the identity with it wherever nobody is owed the last
    // thread's exit value; this is the thread's and is new every time.
    t.run = nextThreadRun();
    // Never a queue's block: nobody is handed its pthread_t to join.
    t.joinable = joinable && !queue;
    t.interpreter->cpu().sp() = (t.stack_base + kThreadStack - 16) & ~15u;
    NSLog(@"ios32: guest thread %zu%s: start %#x arg %#x stack %#x", slot,
          slot < threads_.size() ? " (reused)" : "", t.start, t.arg, t.stack_base);
    // The slot's port, carried over rather than allocated again, and its
    // identity with it unless the slot's last thread still owns that one.
    //
    // A recycled slot used to be given a fresh identity, and the number the
    // last thread here answered pthread_mach_thread_np with then belonged to
    // nothing at all. That is a Mach port somebody may still be holding: a
    // collector records one per thread when it registers it and only forgets
    // it when the thread's key destructor tells it to -- which this side does
    // not run. Boehm, asking about a thread whose slot has been reused, is
    // refused thread_get_state for a port that names no context, and answers
    // the refusal the only way it has, with ABORT("thread_get_state failed").
    // Kept, the port names this slot, which is a live context with a real
    // stack -- what a recycled thread id names on any system.
    //
    // The pthread_t is the same number as the port wherever it can be, and
    // it cannot be where the slot's last thread ended joinable and unjoined:
    // that thread's pthread_t is still its own, a pthread_join of it is owed
    // its exit value, and the thread made here is another thread. It is given
    // a pthread_t no unjoined thread has, and the port stays the slot's; see
    // pthreadForSlot. A port name can be reused, a pthread_t of an unjoined
    // thread cannot.
    //
    // With a kept identity go the thread-locals filed under it, because that
    // is the one thing a new thread must not inherit: pthread_getspecific
    // answers null for a key it has not set, and a slot that kept the last
    // occupant's values would hand a Mono thread a record saying it was
    // already attached. Freshly zeroed for the same reason, which an identity
    // that is not kept is too.
    //
    // And what a kept identity no longer says is that the thread is the one
    // it was: anything that kept it to ask later whether "its" thread has
    // ended would be asking about this one. The queues keep the run beside
    // it for that; see QueueOut.
    uint32_t port = 0;
    bool kept = false;
    const uint32_t keep =
        pthreadForSlot(slot < threads_.size() ? &threads_[slot] : nullptr, &port, &kept);
    // What the occupant before it ran, before its Interpreter goes. A slot's
    // count restarts at zero here, so the sum over the slots is not a total of
    // anything: it goes *down* every time a slot is recycled, and a guest with
    // a queue for its camera recycles one thirty times a second. Anything that
    // differences those sums then reads a negative number -- the frame line
    // below printed 18446744073647459764 instructions on the other threads --
    // and the progress line has been quietly under-reporting the guest's own
    // work for as long as it has added them up.
    if (slot < threads_.size()) retired_thread_steps_ += threads_[slot].stepsSoFar();
    if (slot < threads_.size()) threads_[slot] = std::move(t);
    else threads_.push_back(std::move(t));
    GuestThread& made = slot < threads_.size() ? threads_[slot] : threads_.back();
    made.identity = keep;
    made.port = port;
    if (keep && kept) {
        libc_.forgetThreadLocals(keep);
        clearIdentity(keep);
    }
    // Last, so that nothing the new thread reads is still being written. The
    // slot's *address* is what it is given: threads_ is reserved to
    // kMaxGuestThreads in the constructor, so a slot stays where it is for the
    // life of the session, while its index is only stable until somebody
    // pushes -- and the thread it names outlives this call by definition.
    //
    // Not once the stop has begun: such a thread is never run, as a thread
    // made while the process exits is not.
    if (!stop_threads_.load(std::memory_order_relaxed)) {
        made.hosted = true;
        made.held_for_probe.store(hold_thread_starts_.load(std::memory_order_seq_cst),
                                  std::memory_order_seq_cst);
        made.behind_main.store(!queue && pthread_main_np() ? 1 : 0, std::memory_order_seq_cst);
        GuestThread* self = &made;
        made.host = std::thread([this, self] { hostedThreadMain(self); });
    }
    return made.identity;
}

// The body of a guest thread that has a host thread of its own.
//
// It was the cooperative scheduler's inner loop with the scheduling taken
// out: no bite size that matters, no round robin, no critical-section slices
// to hand back -- the guest's own mutex does that job, and a section held on
// a core of its own simply finishes. What is left is three things: run,
// service traps, and answer a park.
//
// Nothing here takes the bridge for itself. dispatch() takes it per trap and
// the interpreter runs outside it, which is the whole of why this is worth
// doing; see the bridge lock and the unlocked allowlist.
// Hosted guest threads of stopped sessions that were left to finish on their
// own and have not yet: a stop waits three seconds for a session's threads and
// detaches the ones still going (see stopHostedThreads). What such a thread
// has left to do is mostly to give back its autorelease pool, so this is how
// anything that measures after a stop can tell the giving back is not over.
// Of every session the process has run, since the next one may be up by then.
static std::atomic<uint32_t> g_threads_left_to_finish{0};

uint32_t ObjCBridge::threadsLeftToFinish() {
    return g_threads_left_to_finish.load(std::memory_order_acquire);
}

void ObjCBridge::hostedThreadMain(GuestThread* t) {
    t->left_to_finish.store(0, std::memory_order_release);
    // Whose host thread this context is on, for the CPU census.
    pthread_threadid_np(nullptr, &t->host_thread);
    // This thread's own alternate signal stack. enterBridge arms it at the
    // outermost take, and that is too late here: a guest thread runs the
    // interpreter before it makes its first bridge call, and a stack overflow
    // in that window would run the handler on the stack that just overflowed.
    armFaultStack();
    current_thread_ = t;
    own_host_thread_ = true;
    current_ = t->interpreter.get();
    // Held short of its first instruction for m32run --rtsched, until a
    // context stands aside for it or the probe lets it go. Outside every lock,
    // as a thread a core has not reached yet holds nothing. See
    // holdThreadStartsForProbe; never set in the app.
    while (t->held_for_probe.load(std::memory_order_seq_cst) &&
           !stop_threads_.load(std::memory_order_relaxed))
        std::this_thread::sleep_for(std::chrono::microseconds(200));

    // How often it comes up for air. It bounds nothing the guest can see --
    // a run boundary is invisible, which is what --slices exists to keep true
    // -- only how long a teardown waits for this thread to notice it is over.
    constexpr uint64_t kHostedSlice = 131072;
    bool finished = false;
    // The thread's ending: its start routine has returned (or pthread_exit
    // said it had, or it was cancelled), and what is left is the cleanup
    // handlers and the key destructors it owes. See the StopReason::Returned
    // arm below.
    bool exiting = false;
    uint32_t destructor = 0, destructor_arg = 0;
    uint32_t destructors_run = 0;
    // How many guest contexts have host threads at this instant, and the most
    // there have ever been. Counted around the whole life of the thread and
    // not around the parts of it that are executing, deliberately: a parked
    // context still occupies its slot and its core is still its own, and a
    // gauge that dipped every time a decoder slept would answer a different
    // question every run. The high-water mark is kept with a
    // compare-exchange rather than a max of two separate loads, which under
    // several threads reports the smaller one as often as not.
    //
    // It is evidence that the slots are not being taken one after another. It
    // is not the proof that they *ran* at once -- that is the wall clock, and
    // only the wall clock: four guest threads each sleeping 300 ms finish in
    // one sleep here and in four anywhere else. See m32run --hthreads.
    hosted_live_.fetch_add(1, std::memory_order_relaxed);
    // The whole of the guest's life on this thread inside a pool of its own,
    // so that what was autoreleased here is given back while the thread is
    // still the guest's -- and not by pthread_exit, after `done`.
    //
    // Left to the thread's ending, the pool is drained by a TLS destructor,
    // and a guest object in it is a -release that goes back into the guest and
    // waits for the turn. The turn is held by whoever is recycling this slot,
    // and that thread is in the join in createThread, waiting for this one to
    // end: one guest stopped there for good, its main thread queued behind
    // the two of them, the NSOperation that wanted a new thread never coming
    // back.
    @autoreleasepool {
    for (uint32_t live = hosted_live_.load(std::memory_order_relaxed),
                  peak = hosted_peak_.load(std::memory_order_relaxed);
         live > peak; peak = hosted_peak_.load(std::memory_order_relaxed)) {
        if (hosted_peak_.compare_exchange_weak(peak, live,
                                               std::memory_order_relaxed))
            break;
    }
    startBehindMain(*t);
    while (!stop_threads_.load(std::memory_order_relaxed)) {
        // A Mach thread_suspend asked for on this context. Here because here
        // is the safe point: between slices, outside the bridge, with the
        // interpreter's registers exactly the guest's own -- which is what a
        // collector is about to read them for. See machThreadSuspend.
        // Whatever is held, and see parkMainContext for why: a worker inside
        // Unity's preload queue holds that queue's mutex for the whole of the
        // load, so "park only with nothing held" would never stop the one
        // thread a collector most needs stopped. The backstop is the same one
        // and it is there for the same reason -- a stop whose asker died.
        //
        // Timed from the last moment the asker was seen at work, and not from
        // the stop: a collector that is still marking is not an asker that
        // died, and letting this thread go under it is a thread writing into
        // the heap it is walking. No ceiling here as the main context's park
        // has one: this host thread is the guest's own, and the end of the
        // session ends the wait.
        if (t->suspends.load(std::memory_order_acquire) > 0) {
            const double longest = longestStop();
            const double began = CFAbsoluteTimeGetCurrent();
            double until = began + longest;
            t->suspend_parked.store(1, std::memory_order_release);
            while (t->suspends.load(std::memory_order_acquire) > 0 &&
                   !stop_threads_.load(std::memory_order_relaxed)) {
                const double now = CFAbsoluteTimeGetCurrent();
                if (stopAskerAtWork(t->stopped_by.load(std::memory_order_acquire))) {
                    until = now + longest;
                } else if (now >= until) {
                    const uint32_t left = t->suspends.load(std::memory_order_acquire);
                    NSLog(@"ios32: a guest thread was stopped for %.1f s and "
                          @"let itself go; %u stop(s) were still outstanding%s",
                          now - began, left,
                          stopBoundIsTheAskers()
                              ? ", and the context that asked was not there to lift them"
                              : "");
                    t->suspends.store(0, std::memory_order_release);
                    const uint32_t who = t->stopped_by.exchange(0, std::memory_order_acq_rel);
                    for (uint32_t i = 0; i < left; ++i) stopLifted(who);
                    break;
                }
                std::this_thread::sleep_for(std::chrono::microseconds(200));
            }
            t->suspend_parked.store(0, std::memory_order_release);
        }
        // A pthread of the guest's starts with no cumulative flag raised, as
        // a device's does (its FPSCR is the Interpreter's own start:
        // ios32/fp_mode.h): cleared here, where nothing of the host's is
        // left to raise one before its first instruction.
        if (!t->started && !destructor) clearGuestFlags();
        StopReason r = destructor ? t->interpreter->callPointer(destructor, {destructor_arg},
                                                           kHostedSlice)
                       : t->started ? t->interpreter->run(kHostedSlice)
                                    : t->interpreter->callPointer(t->start, {t->arg},
                                                             kHostedSlice);
        t->started = true;
        destructor = 0;
        bool parked = false;
        bool stopped = false;
        bool suspended = false;
        while (r == StopReason::ImportTrap) {
            // Marked for the length of the service, because a context
            // stopped on a trap is executing nothing: its interpreter is
            // parked on the trap thunk and the register file is the one the
            // guest stopped with. That is the state a collector's
            // thread_get_state is asking about, and until this it read as
            // "running". With a scene loader sitting in a host call, the stop
            // asked for it could not be granted in a quarter of a second, the
            // stop was withdrawn, the registers were refused and Boehm answered
            // the refusal with ABORT("thread_get_state failed") inside the
            // player loop.
            //
            // Granting the stop does not let the context go on: the test a
            // few lines below runs the moment the service returns, before any
            // guest instruction, and takes it to the park at the top of the
            // loop. So the collector reads frozen registers and the context
            // is stopped for real by the time it could have moved them.
            BridgeResult br = [&] {
                t->in_host_call.fetch_add(1, std::memory_order_acq_rel);
                BridgeResult out = dispatch(*t->interpreter, t->interpreter->stopImport());
                t->in_host_call.fetch_sub(1, std::memory_order_acq_rel);
                return out;
            }();
            if (!br.handled) {
                // With where it was and how it got there. A guest thread
                // that dies is the only trace of itself -- the app then hangs
                // and nothing further mentions it -- and the message alone
                // names the shim rather than the guest code that called it.
                // A worker that dies holding a mutex leaves the main thread
                // spinning on it for ever, with one line saying only what was
                // not mapped. r7 is a frame pointer in every one of these
                // images; see guestCallChain.
                // The frames only while the window is still this session's.
                NSLog(@"ios32: guest thread stopped: %s (pc %#x, lr %#x)%s",
                      br.error.c_str(), t->interpreter->stopPc(),
                      t->interpreter->cpu().lr() & ~1u,
                      shut_down_ ? "" : guestCallChain(t->interpreter->cpu().r[7]).c_str());
                finished = true;
                break;
            }
            // The park protocol: the shim asked for a yield and left the pc on
            // the trap, so the trap is re-taken when this thread comes back
            // from the wait below.
            if (libc_.takeYield()) {
                parked = true;
                break;
            }
            // And the stop, tested here as well as in the outer loop's own
            // condition, because this inner loop is the one a thread of this
            // shape never leaves.
            //
            // kHostedSlice is what bounds how long a teardown waits: run a
            // slice, come back, look at the flag. That argument holds only for
            // a thread that reaches the outer test, and a guest thread whose
            // body is a frame limiter never does -- it traps, is served, traps
            // again, and the fresh slice each `run` is given is never spent.
            // An audio worker can be exactly that: `[NSThread
            // sleepForTimeInterval:]` and a handful of messages, round and
            // round, so the inner loop above turns some tens of times a second
            // for ever and the outer `while` is not reached once after the
            // launcher asks it to stop.
            //
            // What that cost is the whole of the teardown. `stopHostedThreads`
            // joins this thread before anything else is taken down, so the
            // main thread sits in `pthread_join` with the guest's AVAudioPlayer
            // still decoding its song. The two things a person sees are the one
            // thing: the launcher's list does not come back because the main
            // thread never returns to its run loop, and the music does not stop
            // because the code that stops it is forty lines further down
            // shutdown() than the main thread ever got.
            //
            // Breaking here leaves the guest exactly where a slice boundary
            // would: the trap has been served and the pc is on the instruction
            // after it, which is the state every other ending here leaves too.
            if (stop_threads_.load(std::memory_order_relaxed)) {
                stopped = true;
                break;
            }
            // And a Mach stop, for the reason the paragraph above gives about
            // the teardown flag: the park is at the top of the outer loop, and
            // a thread whose work is one trap after another never gets there.
            // A slice ends early at every trap, so `run` returns StepLimit
            // only for a thread that manages a hundred and thirty thousand
            // instructions without asking this side for anything -- and the
            // thread a collector wants to stop is usually the opposite of
            // that. A worker reading an asset file traps on _memmove a tenth of
            // the time.
            //
            // Behind the switch, and that is about cost rather than about
            // correctness: this loop turns nine million times in five seconds
            // on these apps, and with the switch off `suspends` can never be
            // anything but zero. One predictable branch on a cached bool
            // instead of an atomic load, the same way the park at the trap is
            // written; see dispatch.
            if (__builtin_expect(machThreadsHonest(), 0) &&
                t->suspends.load(std::memory_order_acquire) > 0) {
                suspended = true;
                break;
            }
            r = t->interpreter->run(kHostedSlice);
        }
        if (finished || stopped) break;
        // Round to the top, where the park is.
        if (suspended) continue;
        if (parked) {
            parkHostedThread(*t);
            continue;
        }
        if (r == StopReason::Returned) {
            // Same two endings the pump knows: a start routine returning and
            // pthread_exit leave identical state behind, which is why this is
            // taken here rather than at each place a thread can end.
            if (!exiting) {
                t->exit_value = t->interpreter->cpu().r[0];
                exiting = true;
                // Nothing cancels a thread on its way out.
                t->cancel_state = kCancelDisabled;
            }
            // The handlers it has pushed with pthread_cleanup_push and not
            // popped, the last one first. Their records are in its frames,
            // which are above the sp it ended at.
            if (const uint32_t record = memory_.read<uint32_t>(t->identity + kThreadCleanupOffset);
                record && memory_.isMapped(record) && memory_.regionEnd(record) >= uint64_t{record} + 12) {
                destructor = memory_.read<uint32_t>(record);
                destructor_arg = memory_.read<uint32_t>(record + 4);
                memory_.write<uint32_t>(t->identity + kThreadCleanupOffset, memory_.read<uint32_t>(record + 8));
                continue;
            }
            // And then what pthread's own exit does before the thread is gone:
            // each key's destructor, for each key this thread left a value
            // under, on this thread and before anyone joining it is let go.
            // A runtime's per-thread record is let go of there and nowhere
            // else -- Mono's thread list, Boehm's -- and a slot recycled with
            // the same pthread_self found the last occupant still listed.
            // Passes bounded as PTHREAD_DESTRUCTOR_ITERATIONS bounds them: a
            // destructor that sets its key again is run again, four times at
            // most for each key there is.
            uint32_t fn = 0, value = 0;
            bool owed = false;
            {
                BridgeSection section(*this);
                owed = destructors_run < 4 * libc_.threadLocalDestructors() &&
                       libc_.takeThreadLocalDestructor(*this, &fn, &value);
            }
            if (owed) {
                ++destructors_run;
                destructor = fn;
                destructor_arg = value;
                continue;
            }
            if (destructors_run) {
                static std::atomic<uint32_t> said{0};
                if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
                    NSLog(@"ios32: guest thread %zu ran %u pthread key destructor(s) "
                          @"on its way out",
                          static_cast<size_t>(t - threads_.data()), destructors_run);
                }
            }
            break;
        }
        if (r == StopReason::StepLimit) continue;
        // A fault, or an instruction the processor refuses, that the guest
        // asked to be told about, delivered on the thread that took it as the
        // callback path delivers it on the main one. The signal state is per
        // host thread (see in_signal_handler_), and this host thread is this
        // context's alone, for its life: a handler here that leaves by
        // neither sigreturn nor longjmp is over when the thread is, as a
        // raise or a fault inside it ends the thread below. Without the
        // delivery a runtime that turns a null load into an exception lost
        // the thread instead: a Mono worker died at `ldr r0, [r1]` -- Mono's
        // own null check, which is a load it expects to fault -- and the
        // collector then spun for ever stopping a thread that was still in
        // its list.
        if (r == StopReason::MemoryFault || r == StopReason::Undefined ||
            r == StopReason::UnsupportedOp || r == StopReason::SimdNotLowered) {
            bool delivered = false;
            {
                BridgeSection section(*this);
                const int signum = guestSignalOf(*t->interpreter, r);
                delivered = deliverGuestSignal(*t->interpreter, signum);
            }
            if (delivered) continue;
        }
        reportThreadStop(*t, r);
        break;
    }
    }  // the pool

#if TARGET_OS_IPHONE
    // And whatever CoreAnimation is still holding for this thread, committed
    // here rather than left to the thread's own ending.
    //
    // Touching a layer opens an implicit CATransaction on the thread that did
    // it, and a transaction nobody commits is committed by CoreAnimation's own
    // pthread destructor when the thread ends. That can take the launcher down:
    // a guest thread runs the guest's UI work, exits, and the commit that
    // follows runs a layout pass with no frame under it that any @try owns --
    // CoreAutoLayout raises "Modifications to the layout engine must not be
    // performed from a background thread" inside _pthread_tsd_cleanup, which
    // reaches std::terminate and abort()s. There is nothing between those two
    // that can catch anything.
    //
    // Here there is: the guest is no longer running on this thread, and the
    // commit is inside a handler. Before `done` and not after it, for the
    // reason the pool above is: a commit can lay out a guest view, and past
    // `done` the thread recycling this slot is in a join holding the turn.
    // It is a second line and not the fix -- the fix is that a UI send from a
    // worker is made on the main thread and never opens a transaction here at
    // all (see mainThreadOnlyReceiver) -- but a guest that reaches
    // CoreAnimation some other way should cost its own session and not the
    // launcher.
    //
    // Free on a thread that never touched a layer, which is nearly all of
    // them: with nothing outstanding this is a lock and a null test.
    @try {
        @autoreleasepool {
            [CATransaction flush];
        }
    } @catch (NSException* e) {
        NSLog(@"ios32: guest thread %zu left CoreAnimation something it could "
              @"not commit from a thread of its own: %@",
              static_cast<size_t>(t - threads_.data()), ios32::exceptionNameAndReasonForTheLog(e));
    }
#endif

    // Published under the section, because everything that reads it -- the
    // pump, pthread_join, createThread's recycling scan -- reads it there.
    // This is also the last thing this thread does that takes anything at all
    // -- the pool and CoreAnimation are both done with above -- see the join
    // in createThread.
    {
        BridgeSection section(*this);
        // The exception port this thread set goes with it, as a thread's own
        // ports go with the thread in the kernel. A slot's port is the next
        // thread's too (see createThread), and that thread would otherwise
        // have its faults raised on a port it never set. By the slot's port,
        // which is the name the guest set it under.
        libc_.machExceptions().setThread(t->port, MachExceptions::Port{});
        t->done = true;
        // And whatever it had stopped has nobody to lift it; see
        // stopAskerAtWork.
        t->stops_asked.store(0, std::memory_order_release);
        // One real-time thread fewer, if it was one.
        if (rt_threads_.load(std::memory_order_relaxed)) rtCount();
    }
    // A context waiting for this thread to stop has that now.
    rtNoteEvent();
    hosted_live_.fetch_sub(1, std::memory_order_relaxed);
    t->host_thread = 0;
    current_thread_ = nullptr;
    own_host_thread_ = false;
    current_ = nullptr;
    // A joiner is parked on exactly this.
    wakeParkedThreads();


    // The last line of the thread, and it has to be the last: from here the
    // alternate stack armed at the top belongs to whichever thread asks for
    // one next, so nothing after this may run guest code or fault into the
    // guest window. What is left is std::thread's own epilogue, which does
    // neither.
    //
    // A guest thread is not a long-lived thing when a queue is what made it.
    // A block dispatched onto a queue of the guest's own gets one of these
    // each (handQueueBlockToThread), and a camera filter chain dispatches one
    // per frame: thirty threads a second, each of which used to take half a
    // megabyte of alternate stack and never give it back. See armFaultStack for
    // what that cost.
    releaseFaultStack();
    // Counted off if the stop counted it; see stopHostedThreads, which reads
    // the 2 as "finished before it was given up on".
    if (t->left_to_finish.exchange(2, std::memory_order_acq_rel) == 1)
        g_threads_left_to_finish.fetch_sub(1, std::memory_order_acq_rel);
    t->exited.store(1, std::memory_order_release);
}

void ObjCBridge::idleGuestThread(double seconds) {
    if (GuestThread* t = current_thread_) {
        if (t->host.joinable()) t->idle_until = CFAbsoluteTimeGetCurrent() + seconds;
    }
}

// ---- Real-time priority, as a device with one core had it
//
// A guest's threads run side by side here, each on a host thread of its own,
// and what the guest asked of the scheduler was accepted and dropped. That is
// wrong for more than speed. Until the iPad 2 every device had one core, and
// on one core a thread made SCHED_FIFO above the thread that wakes it is not
// a hint: it runs the moment it is runnable and until it blocks, and the
// thread below it does not execute one instruction in between. Code written
// there could lean on that and some did. A guest's thread class can sleep with
// `lock; pthread_cond_wait; unlock` and no predicate, and wake with a bare
// pthread_cond_signal; with its workers made and then given SCHED_FIFO at 47,
// above a main thread at 31, every signal the main thread sent landed on a
// worker already asleep in its wait, because the worker had always run that
// far before the main thread could run at all. Side by side, the main thread
// signals a file loader still on its way to the wait, the signal is lost and
// the loader sleeps for good with a request queued.
//
// So the scheduling is kept, and a context stands aside for a real-time
// thread above it at the three points that code leans on:
//
//   - having raised a thread above itself, or made one there, it waits until
//     that thread first reaches a wait. A thread started paused is asleep in
//     its `while (paused) Sleep()` before its maker clears the flag;
//   - about to signal or broadcast a condition, it waits for a thread that
//     last slept on that same condition and is running now: one on its way
//     back to it. That is the loader, and the signal finds it registered;
//   - having signalled or broadcast a condition such a thread is registered
//     on, it waits until the thread is in a wait again, or has ended.
//
// And at no others. Hundreds of guests of that era give a mixer or a worker
// a real-time priority and are right beside it today; a context that waited
// for every running real-time thread, or at every unlock, would be serialised
// with threads it never depended on. An unlock in particular is not a point:
// who gets a mutex first is not something its waiters can have relied on,
// since a wait for one is a loop on the mutex by nature. And a running thread
// that last slept on some other condition is not on its way to this one.
//
// "In a wait" is a trap that asked for a yield -- a condition, a semaphore, a
// sleep, a join, a Mach receive -- or a guest mutex's own wait: rt_waiting,
// kept by the thread at the end of each trap, and waits_for.
//
// Each wait has a cap (kRtHandoffCap), because a thread that never stops
// must not take the launcher's main thread with it, and one that runs the
// cap out kRtStrikes times without once being seen in a wait is not waited
// for again until it is.
//
// The main context keeps the promises its other waits keep while it stands
// here, as the condition wait's own loop does: a worker's UI send is run, a
// stop asked of it is honoured, and the turn and the section are lent for
// the length of each sleep, so the thread it waits for can reach the bridge.
//
// Not done from a callback on a thread a framework lent, whose priority is
// not the guest's to say and whose time is somebody else's.
static bool rtPolicy(int32_t policy) {
    return policy == 4 /* SCHED_FIFO */ || policy == 2 /* SCHED_RR */;
}

bool ObjCBridge::rtHandoffOn() const {
    if (rt_env_ >= 0) return rt_env_ != 0;
    return guestSingleCoreEra();
}

// ---- A new thread beside a main thread at work
//
// The main thread's priority is 47 and a thread NSThread makes has 31, on an iPhone 5
// of iOS 9 whatever the app was linked against (tools/devprobe, fw_thread_start). With
// one core left to the two of them a thread just started did not run while the main
// thread worked: not for 43 to 365 ms, by when the work had brought the main thread's
// priority down, and at the first moment the main thread slept, for a millisecond or in
// its run loop. A run loop asked without a wait let nobody in.
//
// Every device before the iPad 2 had one core, so there a thread started in the launch
// began after the launch was over, the first layout and the first picture with it. A
// guest starts the thread it draws from in -applicationDidBecomeActive: and draws from
// its view's first -layoutSubviews as well; side by side both make the game's textures
// and take the first step of its loading, and the loading never ends.
//
// So the first body on such a thread waits for the main thread to stop for something:
// its run loop about to sleep, or a wait of the guest's own. Not for one of the
// framework's, which nothing here sees, and not for a main thread that never stops:
// after kStartBehindMain it begins beside it, as it did there, and so does every other
// until the main thread has stopped once more and a second is over: a game whose loader
// reads each file on a thread of its own while the main thread spins would wait at each.
//
// A thread that was given the main thread's priority or more begins at once. A block for
// a global queue waited there and does not here.
//
// So does one that another thread of the guest's starts. On one core a thread starts
// nothing while the main thread works, for it does not run then, and on that phone the new
// one was running before its maker had gone on (fw_thread_pair). Held for the main thread
// here, beside a maker that runs on, it is late: a game's drawing thread starts one for the
// network if none has said that it runs, looked again a frame later, started a second, and
// one of the two died of what both wrote.
//
// One pthread_create made waits too, which on that phone it did not. A guest of iPhone
// OS 3 makes one in -applicationDidFinishLaunching: that sets up the same things as its
// -applicationDidBecomeActive:, and side by side each read what the other had not made
// yet, so its own system cannot have run them together.
//
// IOS32_STARTS_BEHIND_MAIN=0 starts every thread at once, and =1 holds them for a guest
// of any date.
static constexpr double kStartBehindMain = 0.25;
static constexpr double kMainPriority = 47.0 / 63.0;  // as -[NSThread threadPriority] says it

static bool startsBehindMain() {
    static const int asked = [] {
        const char* v = getenv("IOS32_STARTS_BEHIND_MAIN");
        return !v || !*v ? -1 : *v != '0';
    }();
    return asked < 0 ? guestSingleCoreEra() : asked != 0;
}

void ObjCBridge::noteAStartByAThread(const void* receiver, const char* sel, const std::vector<uint64_t>& storage) {
    if (!startsBehindMain() || pthread_main_np()) return;
    const auto argument = [&](size_t i) { return i < storage.size() ? reinterpret_cast<id>(storage[i]) : nil; };
    std::vector<const void*> started;
    const auto operation = [&](id op) {
        // Whose method an operation made of a target and a selector runs.
        if (op && classDescendsFrom(object_getClass(op), objc_getClass("NSInvocationOperation")))
            if (id target = [[(NSInvocationOperation*)op invocation] target]) op = target;
        started.push_back(op);
    };
    if (strcmp(sel, "addOperation:") == 0) operation(argument(2));
    else if (strcmp(sel, "addOperations:waitUntilFinished:") == 0) for (id op in (NSArray*)argument(2)) operation(op);
    else if (strcmp(sel, "detachNewThreadSelector:toTarget:withObject:") == 0) started.push_back(argument(3));
    else if (sel[0] == 'p' || classDescendsFrom(object_getClass((id)receiver), objc_getClass("NSThread")))
        started.push_back(receiver);
    std::lock_guard<std::mutex> held(started_by_threads_mutex_);
    started_by_threads_.insert(started_by_threads_.end(), started.begin(), started.end());
    // What never begins is not kept for good.
    if (started_by_threads_.size() > 64)
        started_by_threads_.erase(started_by_threads_.begin(), started_by_threads_.end() - 64);
}

void ObjCBridge::startBehindMain(const std::string& body, const void* whose) {
    if (!startsBehindMain() || pthread_main_np()) return;
    {
        std::lock_guard<std::mutex> held(started_by_threads_mutex_);
        for (const void* one : {whose, (const void*)NSThread.currentThread}) {
            const auto at = std::find(started_by_threads_.begin(), started_by_threads_.end(), one);
            if (at == started_by_threads_.end()) continue;
            started_by_threads_.erase(at);
            return;
        }
    }
    // A thread of a pool that has had one already is not new.
    static thread_local bool begun = false;
    if (begun) return;
    begun = true;
    if (NSThread.currentThread.threadPriority >= kMainPriority - 0.01) return;
    beginBehindMain(("-" + body).c_str(), [] { return false; });
}

void ObjCBridge::startBehindMain(GuestThread& t) {
    if (!startsBehindMain()) return;
    // The main thread may raise it a moment after it has made it.
    const auto goes_on = [&t] { return !t.behind_main.load(std::memory_order_seq_cst); };
    if (!goes_on()) beginBehindMain("pthread_create", goes_on);
}

void ObjCBridge::beginBehindMain(const char* body, const std::function<bool()>& goes_on) {
    const double began = CFAbsoluteTimeGetCurrent();
    const bool stopped = main_rests_.await(kStartBehindMain, [&] {
        return shut_down_ || died_ || stop_threads_.load(std::memory_order_relaxed) || goes_on();
    });
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 8)
        NSLog(@"ios32: a thread on %s began %.0f ms behind the main thread, %s", body,
              (CFAbsoluteTimeGetCurrent() - began) * 1000, stopped ? "which has stopped" : "which is still at work");
}

void ObjCBridge::rtCount() {
    uint32_t n = 0;
    for (const GuestThread& t : threads_) {
        // An adopted slot's `done` says the pump has nothing to run there,
        // not that the context has ended; see adoptGuestContext.
        if (rtPolicy(t.sched_policy) && (t.adopted || !t.done)) ++n;
    }
    rt_threads_.store(n, std::memory_order_relaxed);
}

bool ObjCBridge::rtParked(const GuestThread& t) {
    if (!t.adopted && t.done) return true;
    if (t.rt_waiting.load(std::memory_order_seq_cst) != 0) return true;
    // Blocked on a guest mutex -- unless it has just been given it. That
    // wait takes the mutex outside the section and says so only once it is
    // back inside, and a thread in between is one that is about to run.
    const uint32_t mutex = t.waits_for.load(std::memory_order_seq_cst);
    return mutex != 0 && guestMutexOwner(mutex) != t.identity;
}

void ObjCBridge::rtNoteEvent() {
    // The other half of the pair in rtWait: a waiter raises rt_waiters_ and
    // then looks at the thread, the thread writes its state and then looks
    // at rt_waiters_, so one of the two sees the other. The lock is taken
    // and dropped for the reason guestMutexFreed takes its own: it waits out
    // a waiter caught between its predicate and its sleep.
    if (!rt_waiters_.load(std::memory_order_seq_cst)) return;
    rt_events_.fetch_add(1, std::memory_order_seq_cst);
    { std::lock_guard<std::mutex> g(rt_mutex_); }
    rt_cv_.notify_all();
}

// What a trap left its context in, said as the trap's last act inside the
// section: in a wait, if the shim asked for a yield -- which is every wait a
// thread makes but a guest mutex's own, and the trap is taken again until it
// is over -- and running otherwise. Inside the section so that the wait a
// signal ends and the note that it has ended are one step to a reader there:
// a thread woken a moment ago must not read as one still asleep, or the
// signal after this one is sent to nobody.
void ObjCBridge::rtNoteTrap() {
    GuestThread* t = current_thread_;
    if (!t) return;
    const bool waiting = libc_.yieldAsked();
    if (waiting == (t->rt_waiting.load(std::memory_order_relaxed) != 0)) return;
    if (waiting) {
        t->rt_waiting.store(1, std::memory_order_seq_cst);
    } else {
        // In this order: a reader that saw the count moved and the flag
        // still up would take a thread that has just woken for one asleep
        // again.
        t->rt_waiting.store(0, std::memory_order_seq_cst);
        t->rt_wakes.fetch_add(1, std::memory_order_seq_cst);
    }
    rtNoteEvent();
}

// The watch a host thread has open on what its semaphore posts wake; see
// watchGuestWakes. One a thread, because a post is made by the thread whose
// guest code made it, and the pump's watch is over its own callback's.
static thread_local std::vector<ObjCBridge::GuestWake>* t_guest_wakes = nullptr;

void ObjCBridge::watchGuestWakes(std::vector<GuestWake>* into) { t_guest_wakes = into; }

void ObjCBridge::noteGuestWakes(uint32_t sem) {
    std::vector<GuestWake>* into = t_guest_wakes;
    if (!into) return;
    // Parked on this semaphore now, which is what the post ends: wait_sem is
    // written by the wait that found nothing to take and cleared by the one
    // that takes, and rt_waiting says the trap left the thread asleep. Read
    // inside the section, where both are written, so a thread cannot be
    // between the two.
    for (size_t i = 0; i < threads_.size(); ++i) {
        const GuestThread& t = threads_[i];
        if ((!t.adopted && t.done) || t.wait_sem != sem) continue;
        if (t.rt_waiting.load(std::memory_order_seq_cst) == 0) continue;
        into->push_back({i, t.run, t.rt_wakes.load(std::memory_order_seq_cst)});
    }
}

bool ObjCBridge::guestWakesAnswered(const std::vector<GuestWake>& woke) {
    for (const GuestWake& w : woke) {
        if (w.slot >= threads_.size()) continue;
        GuestThread& t = threads_[w.slot];
        // Ended, or the slot is somebody else's now: nothing left to answer.
        if (t.run != w.run || (!t.adopted && t.done)) continue;
        // Took the post -- it came out of the wait it was in -- and has
        // stopped again: in a wait, or blocked on a guest mutex. A thread
        // still asleep in the wait the post ends has not run yet, however
        // asleep it looks.
        if (t.rt_wakes.load(std::memory_order_seq_cst) == w.wakes) return false;
        if (!rtParked(t)) return false;
    }
    return true;
}

bool ObjCBridge::renderSettleOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_RENDER_SETTLE");
        return !(v && *v == '0');
    }();
    return on;
}

// A slice's length: 23.2 ms at 1,024 frames and 44.1 kHz, which is the most a
// device would have left between two asks, and so the most a single wait may
// take anyway. What the share has to buy is the slices a frame needs beyond
// the one asked without a wait. On the phone under the interpreter a frame
// is about 33 ms and a slice 23.2, so real time is 1.43 slices a frame and
// more as the waits lengthen the frame; a refill after a stall wants more
// again. FMOD's mixer used 10-18 % of a core at about thirty wakes a second
// there, 3-6 ms a wake (inferred: the time from a post to its next wait was
// not measured on the phone). The model in tests/checks/audio.py keeps real
// time with answers of up to 12 ms on this share and of up to 6 ms on half of
// it, and costs the frame what the answers take, not the share: a pump is
// made longer by the share only after a stall, or by a thread that does not
// answer, and that last once in a hold (see RenderSettle::hold_until).
double ObjCBridge::renderSettleWaitSeconds(double slice_seconds) {
    static const double ms = [] {
        const char* v = getenv("IOS32_RENDER_SETTLE_WAIT");
        if (!v || !*v) return -1.0;
        const double n = strtod(v, nullptr);
        return n < 0.0 ? 0.0 : n > 1000.0 ? 1000.0 : n;
    }();
    return ms < 0.0 ? slice_seconds : ms / 1000.0;
}

static double steadySeconds() {
    return std::chrono::duration<double>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

ObjCBridge::WakeWait ObjCBridge::awaitGuestWakes(const std::vector<GuestWake>& woke,
                                                 double until) {
    auto ending = [this] {
        return shut_down_ || died_ || stop_threads_.load(std::memory_order_relaxed) ||
               goodbyeOverran();
    };
    if (ending()) return WakeWait::Ended;
    // Only for a thread that runs by itself -- a hosted thread, or a
    // framework's thread with a guest context -- as rtWait sleeps only for
    // one of those.
    bool host_side = false;
    for (const GuestWake& w : woke) {
        if (w.slot >= threads_.size()) continue;
        const GuestThread& t = threads_[w.slot];
        if (t.run != w.run || (!t.adopted && t.done)) continue;
        if (t.hosted || t.adopted) host_side = true;
    }
    if (!host_side) return WakeWait::Refused;
    // A collector that has asked the world to stop is waiting for the main
    // context to reach a trap, and this is not one. Not kept waiting for a
    // slice of audio: the pump leaves, and the main context goes on to its
    // next trap, where it parks.
    auto stop_asked = [this] {
        return !current_thread_ && machThreadsHonest() &&
               main_suspends_.load(std::memory_order_acquire) > 0;
    };
    if (stop_asked()) return WakeWait::Refused;
    // This thread's interpreter, as the regain leaves it: nothing runs on
    // this thread while it waits, but the waits that lend the turn all put it
    // back after the regain (waitOutMainSleep), and so does this one.
    Interpreter* const was = current_;
    WakeWait got = WakeWait::Unanswered;
    // Raised before the turn is lent, so that every trap a woken thread ends
    // in a wait after this is heard: rtNoteTrap notifies only while somebody
    // is listening.
    rt_waiters_.fetch_add(1, std::memory_order_seq_cst);
    const LentTurn lent = lendGuestTurn();
    for (;;) {
        // Before the look, so that a thread which stops between the look and
        // the sleep has already moved it.
        const uint64_t seen = rt_events_.load(std::memory_order_seq_cst);
        bool answered;
        {
            BridgeSection section(*this);
            if (ending()) {
                got = WakeWait::Ended;
                break;
            }
            answered = guestWakesAnswered(woke);
        }
        if (answered) {
            got = WakeWait::Answered;
            break;
        }
        if (stop_asked()) {
            got = WakeWait::Cut;
            break;
        }
        const double left = until - steadySeconds();
        if (left <= 0.0) break;
        std::unique_lock<std::mutex> lk(rt_mutex_);
        rt_cv_.wait_for(lk, std::chrono::duration<double>(left < 0.001 ? left : 0.001), [&] {
            return rt_events_.load(std::memory_order_seq_cst) != seen ||
                   stop_threads_.load(std::memory_order_relaxed);
        });
    }
    regainGuestTurn(lent);
    rt_waiters_.fetch_sub(1, std::memory_order_seq_cst);
    current_ = was;
    return got;
}

ObjCBridge::SettleStep ObjCBridge::settleBeforeSlice(RenderSettle& s, double slice_seconds,
                                                     double* pump_until, const void* unit,
                                                     uint64_t slice_no) {
    if (s.woke.empty()) return SettleStep::Ask;
    static const bool watch_render = getenv("IOS32_RENDERWATCH") != nullptr;
    const bool on = renderSettleOn();
    double now = steadySeconds();
    bool answered = guestWakesAnswered(s.woke);
    bool lapsed = now - s.asked_at >= slice_seconds;
    // How long this look waited in the pump, for the trace; negative when it
    // did not.
    double waited = -1.0;
    if (on && !answered && !lapsed && now >= s.hold_until) {
        // A slice's length by default, and a 1024-frame one's where the
        // guest prefers a shorter I/O buffer: a pump then asks for more of
        // them, for the same length of sound.
        const double share = renderSettleWaitSeconds(std::max(slice_seconds, 1024 / 44100.0));
        // The pump's first wait has the whole share. A later one is not
        // begun with less of it left than an answer has been taking: it
        // would spend the rest and leave all the same.
        const bool first = *pump_until == 0.0;
        const double end = first ? now + share : *pump_until;
        const double until = std::min(s.asked_at + slice_seconds, end);
        if (share > 0.0 && until > now && (first || until - now >= s.answer_s)) {
            if (first) *pump_until = end;
            const WakeWait w = awaitGuestWakes(s.woke, until);
            if (w == WakeWait::Ended) return SettleStep::Stop;
            if (w != WakeWait::Refused) {
                const double after = steadySeconds();
                waited = after - now;
                now = after;
                if (!s.deferred) {
                    s.deferred = true;
                    ++s.waits;
                }
                ++s.pump_waits;
                s.pump_wait_s += waited;
                if (waited > s.pump_wait_worst_s) s.pump_wait_worst_s = waited;
                lapsed = now - s.asked_at >= slice_seconds;
                if (w == WakeWait::Answered) {
                    answered = true;
                    ++s.pump_answered;
                    s.answer_s = s.answer_s == 0.0 ? waited : 0.75 * s.answer_s + 0.25 * waited;
                    s.hold_s = 0.0;
                } else if (w == WakeWait::Unanswered && (first || lapsed)) {
                    // A whole share, or a whole slice, and no answer: this
                    // thread does not answer in the time a pump can give it.
                    s.hold_s = s.hold_s > 0.0 ? std::min(s.hold_s * 2.0, 4.0) : 0.25;
                    s.hold_until = now + s.hold_s;
                    ++s.pump_holds;
                }
            }
        }
    }
    if (watch_render && (answered || lapsed || !on)) {
        static uint32_t lines = 0;
        if (++lines <= 2000) {
            char waited_note[64] = "";
            if (waited >= 0.0)
                snprintf(waited_note, sizeof waited_note, ", after %.2f ms waiting in the pump",
                         waited * 1000.0);
            NSLog(@"ios32: render watch: unit %p slice %llu asked %.2f ms after "
                  @"the one before, which woke %zu thread(s): %s%s",
                  unit, (unsigned long long)slice_no, (now - s.asked_at) * 1000.0,
                  s.woke.size(),
                  answered ? "answered" : lapsed ? "not answered, a slice's length on"
                                                 : "not answered",
                  waited_note);
        }
    }
    if (!on || answered) {
        s.woke.clear();
        return SettleStep::Ask;
    }
    if (!lapsed) {
        if (!s.deferred) {
            s.deferred = true;
            ++s.waits;
        }
        return SettleStep::Leave;
    }
    ++s.lapsed;
    s.woke.clear();
    return SettleStep::Ask;
}

void ObjCBridge::noteGuestWakesForProbe(uint32_t sem) { noteGuestWakes(sem); }

bool ObjCBridge::threadSched(uint32_t thread, int32_t* policy, int32_t* priority) {
    if (thread == main_identity_) {
        *policy = main_sched_policy_;
        *priority = main_sched_priority_;
        return true;
    }
    const GuestThread* t = threadForIdentity(thread);
    if (!t) return false;
    *policy = t->sched_policy;
    *priority = t->sched_priority;
    return true;
}

void ObjCBridge::setThreadName(const std::string& name) {
    GuestThread* t = current_thread_;
    if (!t) {
        main_thread_name_ = name;
        return;
    }
    t->name = name;
    // The host thread as well, where it is this thread's own for its whole
    // life -- not a framework's thread lent to a callback, or the launcher's
    // main thread, whose names are theirs -- and this is it.
    uint64_t self = 0;
    pthread_threadid_np(nullptr, &self);
    if (t->hosted && !t->adopted && t->host_thread == self) pthread_setname_np(name.c_str());
}

std::string ObjCBridge::threadName(uint32_t thread) {
    if (thread == main_identity_) return main_thread_name_;
    const GuestThread* t = threadForIdentity(thread);
    return t ? t->name : std::string();
}

bool ObjCBridge::setThreadSched(Interpreter& interpreter, uint32_t thread,
                                int32_t policy, int32_t priority) {
    if (thread == main_identity_) {
        main_sched_policy_ = policy;
        main_sched_priority_ = priority;
        return true;
    }
    GuestThread* t = threadForIdentity(thread);
    if (!t) return false;
    // A fresh start for whoever waits for it, where anything changed: what
    // it did at its old priority is not what it will do at this one.
    if (t->sched_policy != policy || t->sched_priority != priority) {
        t->rt_strikes = 0;
        t->rt_written_off = false;
    }
    t->sched_policy = policy;
    t->sched_priority = priority;
    // Not what a thread made by the main one inherits: UIKit's 47 is the main thread's
    // base priority, and pthread_getschedparam says 31 of it all the same.
    if (rtPolicy(policy) || priority >= std::max(main_sched_priority_, 47))
        t->behind_main.store(0, std::memory_order_seq_cst);
    rtCount();
    // Raised above the caller, it has the core until it stops: a thread made
    // a moment ago and then given its priority -- the usual order -- runs as
    // far as its first wait before the thread that made it goes on. That
    // thread and no other; what else is running at a real-time priority was
    // running before this call and is not what it was about.
    const GuestThread* self = current_thread_;
    const int32_t mine = self ? self->sched_priority : main_sched_priority_;
    if (rtActive() && t != self && rtPolicy(policy) && priority > mine)
        rtWait(interpreter, {{t, false, 0}});
    return true;
}

void ObjCBridge::rtSettleCond(Interpreter& interpreter, uint32_t cond) {
    if (!rtActive()) return;
    const GuestThread* self = current_thread_;
    const int32_t mine = self ? self->sched_priority : main_sched_priority_;
    std::vector<RtTarget> watched;
    uint32_t live = 0;
    for (GuestThread& t : threads_) {
        if (!rtPolicy(t.sched_policy) || (!t.adopted && t.done)) continue;
        ++live;
        if (&t == self || t.sched_priority <= mine) continue;
        // On its way back to this condition, as far as anybody can tell:
        // it is where the thread last slept. One that last slept somewhere
        // else, or never on a condition at all, is doing work of its own.
        if (t.last_cond != cond) continue;
        watched.push_back({&t, false, 0});
    }
    // Kept true here as well as where it is set: a thread that ended under
    // the pump is found by the next signal.
    rt_threads_.store(live, std::memory_order_relaxed);
    if (!watched.empty()) rtWait(interpreter, watched);
}

void ObjCBridge::rtHandOffCond(Interpreter& interpreter, uint32_t cond) {
    if (!rtActive()) return;
    const GuestThread* self = current_thread_;
    const int32_t mine = self ? self->sched_priority : main_sched_priority_;
    std::vector<RtTarget> watched;
    for (GuestThread& t : threads_) {
        if (&t == self || (!t.adopted && t.done)) continue;
        // Registered and not yet woken by an earlier signal.
        if (t.wait_cond != cond || t.wait_reacquiring) continue;
        if (!rtPolicy(t.sched_policy) || t.sched_priority <= mine) continue;
        watched.push_back({&t, true, t.rt_wakes.load(std::memory_order_seq_cst)});
    }
    if (watched.empty()) return;
    // A park hears of a signal at its next cap otherwise (see kParkSlice),
    // and the caller is about to wait for exactly that. The lock for the
    // reason rtNoteEvent takes one.
    { std::lock_guard<std::mutex> g(park_mutex_); }
    park_cv_.notify_all();
    rtWait(interpreter, watched);
}

void ObjCBridge::rtWait(Interpreter& interpreter, const std::vector<RtTarget>& watched) {
    if (shut_down_ || died_ || stop_threads_.load(std::memory_order_relaxed)) return;
    GuestThread* self = current_thread_;
    // A callback on a thread a framework lent: see the note above.
    if (self && self->adopted && !self->thread_body) return;
    // The first thread the caller still has to wait for, and whether any of
    // them is on a host thread of its own -- which is what there is to sleep
    // for. `strike` is the cap running out: every thread still owed is
    // charged one.
    bool host_side = false;
    auto owed = [&](bool strike) -> GuestThread* {
        host_side = false;
        GuestThread* first = nullptr;
        for (const RtTarget& w : watched) {
            GuestThread& t = *w.thread;
            // Ended, or its slot gone to somebody else.
            if (!rtPolicy(t.sched_policy) || (!t.adopted && t.done)) continue;
            const bool parked = rtParked(t);
            // Seen in a wait: whatever it ran out before, it is not a
            // spinner.
            if (parked) {
                t.rt_strikes = 0;
                t.rt_written_off = false;
            }
            if (t.rt_written_off) continue;
            // Asleep, and -- if the caller woke it -- having taken the wake:
            // a thread signalled a moment ago is still in the wait the
            // signal ends.
            const bool took =
                !w.woken || t.rt_wakes.load(std::memory_order_seq_cst) != w.wakes;
            if (parked && took) continue;
            if (strike && ++t.rt_strikes >= kRtStrikes) {
                t.rt_written_off = true;
                if (!rt_spinner_said_) {
                    rt_spinner_said_ = true;
                    NSLog(@"ios32: guest thread %zu, at real-time priority %d, "
                          @"ran through %u waits of %.0f ms without stopping; "
                          @"nobody waits for it again until it has slept",
                          static_cast<size_t>(&t - threads_.data()),
                          t.sched_priority, kRtStrikes, kRtHandoffCap * 1000.0);
                }
            }
            if (!first) first = &t;
            if (t.hosted || t.adopted) host_side = true;
        }
        return first;
    };
    if (!owed(false)) return;
    if (watched.front().woken) ++rt_handoffs_; else ++rt_waits_;
    // Standing aside is what lets a thread m32run --rtsched is holding short
    // of its first instruction go on; see holdThreadStartsForProbe.
    for (const RtTarget& w : watched)
        w.thread->held_for_probe.store(0, std::memory_order_seq_cst);
    const double give_up = CFAbsoluteTimeGetCurrent() + kRtHandoffCap;
    rt_waiters_.fetch_add(1, std::memory_order_seq_cst);
    for (;;) {
        // Before the look, so that a thread which stops between the look
        // and the sleep has already moved it.
        const uint64_t seen = rt_events_.load(std::memory_order_seq_cst);
        if (!owed(false)) break;
        if (shut_down_ || died_ || stop_threads_.load(std::memory_order_relaxed)) break;
        if (CFAbsoluteTimeGetCurrent() >= give_up) {
            ++rt_expiries_;
            owed(true);
            break;
        }
        if (!self) {
            // What the main context's condition wait does for a worker while
            // it waits, for the reasons given there: a UI send only this
            // thread can make, and a stop it would otherwise never reach.
            if (!shut_down_) runPendingMainHops();
            if (machThreadsHonest() &&
                main_suspends_.load(std::memory_order_acquire) > 0) {
                const LentTurn parked = lendGuestTurn();
                parkMainContext(interpreter);
                regainGuestTurn(parked);
            }
            // No pump: the thread waited for runs by itself, and a pump
            // is the guest's queued blocks, run from inside whatever signal
            // brought this context here.
        }
        // Nothing to sleep for: no thread owed has a host thread under it.
        // (Every one does, outside the stop: a thread made after the stop
        // began is never run.)
        if (!host_side) break;
        const LentTurn lent = lendGuestTurn();
        {
            std::unique_lock<std::mutex> lk(rt_mutex_);
            rt_cv_.wait_for(lk, std::chrono::milliseconds(1), [&] {
                return rt_events_.load(std::memory_order_seq_cst) != seen ||
                       stop_threads_.load(std::memory_order_relaxed);
            });
        }
        regainGuestTurn(lent);
        // Somebody else was in the bridge meanwhile; see the mutex wait.
        current_ = &interpreter;
    }
    rt_waiters_.fetch_sub(1, std::memory_order_seq_cst);
}

void ObjCBridge::releaseHeldThreadsForProbe() {
    BridgeSection section(*this);
    for (GuestThread& t : threads_) t.held_for_probe.store(0, std::memory_order_seq_cst);
}

bool ObjCBridge::threadWaitingOn(uint32_t identity, uint32_t cond) {
    BridgeSection section(*this);
    const GuestThread* t = threadForIdentity(identity);
    // An adopted slot's `done` is the pump's, not the context's.
    return t && (t->adopted || !t->done) && t->wait_cond == cond;
}

bool ObjCBridge::threadWrittenOff(uint32_t identity) {
    BridgeSection section(*this);
    const GuestThread* t = threadForIdentity(identity);
    return t && t->rt_written_off;
}

bool ObjCBridge::parkWakeOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_PARK_WAKE");
        return !(v && *v == '0');
    }();
    return on;
}

void ObjCBridge::parkHostedThread(GuestThread& t) {
    hosted_parks_.fetch_add(1, std::memory_order_relaxed);
    ++t.parks;
    const double park_began = CFAbsoluteTimeGetCurrent();
    // The semaphore the trap in front of this park could not take from, if
    // that is what asked for it. Taken off the thread whichever way the park
    // goes, so that it speaks for this park and no later one.
    const uint32_t park_sem = t.park_sem;
    const uint64_t sem_posts = t.park_sem_posts;
    t.park_sem = 0;
    // A receive nobody will ever send to, which the wakes below are no answer
    // to: every one of them is somebody else's mutex or condition, and what
    // this thread waits for is none of those. A crash handler can be a thread
    // whose whole body is `while (mach_msg(rcv) != 0);`, and with the ordinary
    // park one went round four hundred and seventy-five million instructions in
    // four minutes, woken by every lock the guest's other threads let go of.
    // Only the teardown ends this one early.
    if (t.idle_until > 0.0) {
        const double left = t.idle_until - CFAbsoluteTimeGetCurrent();
        t.idle_until = 0.0;
        if (left > 0.0) {
            std::unique_lock<std::mutex> lk(park_mutex_);
            park_cv_.wait_for(lk, std::chrono::duration<double>(left), [this] {
                return stop_threads_.load(std::memory_order_relaxed);
            });
        }
        t.parked += CFAbsoluteTimeGetCurrent() - park_began;
        return;
    }
    // Capped whatever happens, and the cap is the whole correctness argument:
    // the trap is re-tested when the wait ends, so a wake nobody sent costs
    // one cap and never a hang. A deadline the thread is already waiting out
    // -- a sleep, a timed condition wait -- is honoured up to that cap and no
    // further, so this never sleeps past a signal it could have seen.
    double slice = kParkSlice;
    // A wait that is over bar its mutex has no deadline left to honour: one
    // already past would end every park at once, and the thread would spin
    // on the mutex rather than sleep until it is let go.
    const double deadline = t.wait_reacquiring ? 0.0 : t.wait_deadline;
    const double until = t.sleep_until > deadline ? t.sleep_until : deadline;
    if (until > 0.0) {
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        const double left = until - (tv.tv_sec + tv.tv_usec / 1e6);
        if (left <= 0.0) return;
        if (left < slice) slice = left;
    }
    // Raised for the length of the park so that a guest mutex being released
    // can tell whether there is anybody to wake at all. Only a hint -- the
    // cap above is what the correctness argument rests on -- so it is raised
    // outside park_mutex_ and read relaxed. See guestMutexFreed.
    // What can end the wait, which is not always a mutex being let go of.
    // A sleep ends on the clock alone, and a condition wait nobody has
    // signalled yet ends on a signal or its deadline; woken by every release
    // in the process, each went back round its trap for nothing. A guest's
    // timed worker did it 1.6 million times a second while the main thread
    // loaded its levels, and the main thread sat blocked behind it for half a
    // minute.
    // A wait that has been signalled and wants its mutex back still listens for
    // the release.
    const bool clock_only = t.sleep_until > 0.0;
    const bool on_signal = !clock_only && t.wait_cond && !t.wait_reacquiring;
    // And a wait on a semaphore ends on a post to it, or on its deadline,
    // which the slice above has already been cut to. No mutex let go of
    // changes a semaphore's count: a managed runtime's pool threads, parked
    // on theirs while the main thread loaded a scene, went round their
    // traps a hundred and fifty thousand times in five seconds, once for
    // each of its unlocks. The post itself wakes this park; see
    // guestSemaphorePosted.
    const bool on_sem = parkWakeOn() && !clock_only && !t.wait_cond && park_sem &&
                        park_sem == t.wait_sem;
    const bool on_release = !clock_only && !on_signal && !on_sem;
    // The signals of its own condition, or of one sharing its cell (see
    // LibcBridge::condSignalsNear): any other's would send it round its trap
    // to find its own generation unmoved. Read where the wait was registered,
    // inside the section, so a signal between that and this park has already
    // moved the cell and ends the park at its first test.
    const uint32_t wait_cond = t.wait_cond;
    const uint64_t signals = t.wait_signals;
    // And a Mach exception raised, which ends the one park that is a receive
    // on the port it was raised on -- and that park is on the clock. See
    // raiseGuardFault.
    const uint64_t raised = libc_.machExceptions().raisedCount();
    parked_now_.fetch_add(1, std::memory_order_relaxed);
    if (on_release) parked_for_release_.fetch_add(1, std::memory_order_relaxed);
    // Before the mutex and before the predicate's first look at the cell;
    // see parked_on_sem_.
    if (on_sem) parked_on_sem_.fetch_add(1, std::memory_order_seq_cst);
    {
        std::unique_lock<std::mutex> lk(park_mutex_);
        // Read before the wait, so a wake that arrives between here and the
        // first predicate evaluation ends the park rather than being lost.
        // See park_gen_.
        const uint64_t seen = park_gen_.load(std::memory_order_acquire);
        park_cv_.wait_for(lk, std::chrono::duration<double>(slice),
                          [this, seen, clock_only, on_signal, wait_cond, signals,
                           raised, on_sem, park_sem, sem_posts] {
                              if (stop_threads_.load(std::memory_order_relaxed))
                                  return true;
                              if (libc_.machExceptions().raisedCount() != raised)
                                  return true;
                              if (clock_only) return false;
                              if (on_signal)
                                  return libc_.condSignalsNear(wait_cond) != signals;
                              if (on_sem)
                                  return libc_.semaphorePostsNear(park_sem) != sem_posts;
                              return park_gen_.load(std::memory_order_acquire) !=
                                     seen;
                          });
    }
    if (on_sem) parked_on_sem_.fetch_sub(1, std::memory_order_seq_cst);
    if (on_release) parked_for_release_.fetch_sub(1, std::memory_order_relaxed);
    parked_now_.fetch_sub(1, std::memory_order_relaxed);
    t.parked += CFAbsoluteTimeGetCurrent() - park_began;
}

// The vertical interrupt, made up to sixty a second.
//
// CRI's decode servers are woken by _adxm_vsync_proc, which _ADXM_ExecVint
// calls, which a guest calls from its own per-frame update. So the rate at
// which its music is decoded is the rate at which its frames come round. On the
// hardware it shipped on that was sixty; one measured here came round 58.6
// times a second on a Mac and 42.5 on a phone in Low Power Mode. Audio decoded
// at seventy per cent of real time is not heard as gaps -- the mixer hands back
// a full slice either way -- but as the music running slow, with a seam
// wherever the mixer plays its last block again.
//
// So the deficit is made up. Sixty a second is what the era's interrupt was,
// the counter is the guest's own -- every condition variable its driver
// signals moves together, so the largest of them counts its ticks -- and the
// ticks this side adds are counted by the same counter, which is what makes
// the loop settle rather than run away.
//
// Nothing happens until the guest has ticked once by itself. _ADXM_ExecVint
// tests a flag and returns before CRI is set up, so an early call is harmless
// and also pointless; waiting for the first one is what keeps this from being
// a claim about an app that merely links the same middleware.
void ObjCBridge::topUpGuestVsync() {
    if (shut_down_ || died_ || vsync_in_) return;
    if (!vsync_looked_) {
        vsync_looked_ = true;
        for (const auto& [img, slide] : loader_.images()) {
            const uint32_t n = img->exportCount();
            const ImageExport* e = img->exports();
            for (uint32_t i = 0; i < n && !vsync_fn_; ++i) {
                if (img->str(e[i].sym_off) == "_ADXM_ExecVint")
                    vsync_fn_ = e[i].addr + slide;
            }
            if (vsync_fn_) break;
        }
        if (vsync_fn_) {
            NSLog(@"ios32: the guest decodes its audio on a vertical interrupt "
                  @"(_ADXM_ExecVint at %#x); it will be made up to 60 Hz when "
                  @"the guest's own frame cannot",
                  vsync_fn_);
        }
    }
    if (!vsync_fn_) return;
    const uint64_t ticks = libc_.maxCondSignals();
    const double now = CFAbsoluteTimeGetCurrent();
    // A tick of any origin, this side's included, restarts the clock. So the
    // rule is "one at least every sixtieth of a second" rather than a deficit
    // to be made up, and it cannot overshoot: a deficit can be paid in a burst
    // and this cannot be paid before it is owed. The first version was a
    // deficit and it took a guest to 66 Hz, which is music playing eleven per
    // cent fast -- a smaller fault than the one being fixed, and still a fault.
    if (ticks != vsync_ticks_) {
        vsync_ticks_ = ticks;
        vsync_last_ = now;
        return;
    }
    // Nothing at all yet: CRI is not set up, and _ADXM_ExecVint would return
    // on its own test. Waiting for the guest's first tick is what keeps this
    // from being a claim about an app that merely links the same middleware.
    if (!ticks) return;
    if (vsync_last_ == 0.0) { vsync_last_ = now; return; }
    if (now - vsync_last_ < 1.0 / 60.0) return;
    // And a gap this long is the app having been away rather than a frame that
    // was late; the ticks it missed are gone and what it needs is the next one
    // on time.
    if (now - vsync_last_ > 0.5) { vsync_last_ = now; return; }
    uint64_t result = 0;
    std::string err;
    vsync_in_ = true;
    const bool ok = callGuest(vsync_fn_, {}, {}, &result, &err);
    vsync_in_ = false;
    if (!ok) {
        NSLog(@"ios32: the vertical interrupt could not be run: %s; the guest "
              @"keeps its own pace from here",
              err.c_str());
        vsync_fn_ = 0;
        return;
    }
    ++vsync_topped_;
    vsync_ticks_ = libc_.maxCondSignals();
    vsync_last_ = now;
}

void ObjCBridge::reportAudioDropout(double ring_ms, double ring_slices,
                                    const char* why) {
    // Enough to see a pattern and not enough to bury the log. A run that goes
    // permanently silent produces one of these per slice otherwise, forty a
    // second, and the counters at shutdown already say how many there were.
    constexpr int kMaxReports = 24;
    static int reports = 0;
    if (reports >= kMaxReports) return;
    ++reports;
    const double now = CFAbsoluteTimeGetCurrent();
    static double last = 0.0;
    const double since = last == 0.0 ? 0.0 : now - last;
    last = now;

    NSLog(@"ios32: audio dropout: %.0f ms (%.1f slices) still queued, not held "
          @"back because %s, %.0f ms since the last one; %s",
          ring_ms, ring_slices, *why ? why : "of a reason nobody has named",
          since * 1000.0, guestThreadReport().c_str());
}

// What every guest thread is doing, and what it has done since this was last
// asked. Shared by the two audio reports: a thread sitting on _usleep having
// run two million steps is pacing itself, and the same line with a few hundred
// is a thread that is not getting a core.
std::string ObjCBridge::guestThreadReport() {
    std::string who;
    for (size_t i = 0; i < threads_.size(); ++i) {
        GuestThread& t = threads_[i];
        if (t.done) continue;
        const uint64_t steps = t.interpreter->steps();
        char buf[160];
        // Where it is, then what it has done since the previous dropout. The
        // pair is the whole point: a thread sitting on _usleep having run two
        // million steps is pacing itself, and the same line with a few hundred
        // is a thread that is not getting a core.
        const uint32_t idx = loader_.importIndexForTrap(t.interpreter->cpu().pc());
        snprintf(buf, sizeof buf, "%s%zu %s +%llu steps +%llu parks/%.0fms",
                 who.empty() ? "" : ", ", i,
                 idx < loader_.imports().size()
                     ? loader_.imports()[idx].symbol.c_str()
                     : "running",
                 (unsigned long long)(steps - t.report_steps),
                 (unsigned long long)(t.parks - t.report_parks),
                 t.parked * 1000.0);
        who += buf;
        t.report_steps = steps;
        t.report_parks = t.parks;
    }
    return who;
}

// The other way a guest's audio fails, and the one no counter could see.
//
// A mixer whose decode has not kept up plays its last block again instead of
// going quiet. The slice is full, the ring is fed, no deadline is missed, and
// what the listener hears is the music running slow with a seam at every
// repeat. So the first block of each run is reported with what everybody was
// doing, the same way a dropout is: which thread was late is the whole
// question, and it is only answerable at that instant.
void ObjCBridge::reportAudioRepeat(double ring_ms, uint64_t run_no) {
    constexpr int kMaxReports = 16;
    static int reports = 0;
    if (reports >= kMaxReports) return;
    ++reports;
    const double now = CFAbsoluteTimeGetCurrent();
    static double last = 0.0;
    const double since = last == 0.0 ? 0.0 : now - last;
    last = now;
    NSLog(@"ios32: audio repeat #%llu: the guest handed back the block before "
          @"it, %.0f ms queued, %.0f ms since the last run; %s",
          (unsigned long long)run_no, ring_ms, since * 1000.0,
          guestThreadReport().c_str());
}


void ObjCBridge::stopHostedThreads() {
    // Nothing held, and nothing may be: a hosted thread on its way out takes
    // the bridge to publish its exit, and one blocked on a guest mutex is
    // waiting on mutex_free_ with the bridge given up and will want it back.
    //
    // "Nothing held" was a requirement this could not meet on its own, and the
    // join below is where that ended. The launcher's stop arrives on the main
    // thread, and the main thread can already be inside the bridge when it
    // does: a guest that runs a nested run loop -- CFRunLoopRunInMode, an
    // alert, a modal wait -- is serviced with the section held, and the tap on
    // the launcher's own bar is delivered by that very loop. So `stop` was
    // re-entered on a thread that held the bridge, and the join waited for
    // five hosted threads that were all sitting in enterBridge waiting for it.
    // Nothing broke the circle: the log ended at `stopping` and the guest's
    // bundle identifier, then `waiting 39 s to enter the bridge; thread
    // 39848994 holds it` -- the main thread's own id -- and the launcher never
    // answered again.
    //
    // Given up for the length of the join and taken back after, which is what
    // GuestRun exists for: whoever above took it gets it back untouched, and
    // meanwhile the threads being stopped can finish.
    const int held = leaveBridgeForGuestRun();
    struct Restore {
        ObjCBridge* b;
        int held;
        ~Restore() { b->enterBridgeAfterGuestRun(held); }
    } restore{this, held};
    if (held) {
        NSLog(@"ios32: the bridge was held here; given up while the guest's "
              @"threads stop");
    }
    stop_threads_.store(true, std::memory_order_relaxed);
    // Both waits, because a thread is in one or the other. The guest-mutex
    // wait's own predicate reads the flag; see the mutex block in dispatch.
    park_cv_.notify_all();
    mutex_free_.notify_all();
    // Said one at a time, because a join that does not return is the shape
    // teardown hangs in and the log otherwise stops with no line to say which
    // thread it stopped on.
    //
    // And bounded, because a thread can be somewhere no flag reaches: inside a
    // host call that will not return. One stop sat in this join for as long as
    // the crawl would wait, on a hosted thread in -[NSLock lock] whose holder
    // was the guest's main context -- which the stop had just ended, so the
    // lock was never going to be let go. Past the deadline such a thread is
    // detached and said. If its call ever does return, the send finds the
    // session shut down and writes nothing back, and the thread's loop finds
    // stop_threads_ and ends without running another instruction; what it costs
    // meanwhile is its host stack.
    const CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 3.0;
    size_t n = 0, left = 0;
    for (GuestThread& t : threads_) {
        if (t.host.joinable()) {
            NSLog(@"ios32: waiting for hosted guest thread %zu of %zu", ++n,
                  threads_.size());
            while (!t.exited.load(std::memory_order_acquire) &&
                   CFAbsoluteTimeGetCurrent() < deadline) {
                usleep(2000);
            }
            if (t.exited.load(std::memory_order_acquire)) {
                t.host.join();
            } else {
                ++left;
                NSLog(@"ios32: hosted guest thread %zu has not stopped (guest pc "
                      @"%#x); it is inside a host call, and is left to finish "
                      @"on its own",
                      static_cast<size_t>(&t - threads_.data()),
                      t.interpreter ? t.interpreter->cpu().pc() : 0u);
                if (t.left_to_finish.exchange(1, std::memory_order_acq_rel) == 0)
                    g_threads_left_to_finish.fetch_add(1, std::memory_order_acq_rel);
                t.host.detach();
            }
        }
        t.hosted = false;
    }
    if (n) {
        NSLog(@"ios32: %zu of %zu hosted guest threads have stopped", n - left, n);
    }
}

bool ObjCBridge::threadFinished(uint32_t identity) {
    BridgeSection section(*this);
    GuestThread* t = threadForIdentity(identity);
    return !t || t->done;
}

uint32_t ObjCBridge::threadExitValue(uint32_t identity) {
    BridgeSection section(*this);
    GuestThread* t = threadForIdentity(identity);
    if (t) return t->exit_value;
    const auto ended = ended_unjoined_.find(identity);
    return ended == ended_unjoined_.end() ? 0 : ended->second.exit_value;
}

size_t ObjCBridge::endedRunsKept() {
    BridgeSection section(*this);
    return ended_unjoined_.size();
}

bool ObjCBridge::endedRunKept(uint32_t pthread) {
    BridgeSection section(*this);
    return ended_unjoined_.count(pthread) != 0;
}

uint32_t ObjCBridge::queueThread(uint32_t queue) {
    BridgeSection section(*this);
    auto it = queue_out_.find(queue);
    return it == queue_out_.end() ? 0 : it->second.thread;
}

uint32_t ObjCBridge::blockThread(uint32_t block) {
    BridgeSection section(*this);
    for (const auto& q : queue_out_) {
        if (q.second.block == block) return q.second.thread;
    }
    for (const QueueOut& b : blocks_out_) {
        if (b.block == block) return b.thread;
    }
    return 0;
}

size_t ObjCBridge::freeGuestThreads() {
    BridgeSection section(*this);
    size_t live = 0;
    for (const GuestThread& t : threads_) {
        if (t.countsAsGuestThread()) ++live;
    }
    return live < kMaxGuestThreads ? kMaxGuestThreads - live : 0;
}

size_t ObjCBridge::blocksWaitingOn(uint32_t queue) {
    BridgeSection section(*this);
    return std::count_if(queued_blocks_.begin(), queued_blocks_.end(),
                         [&](const QueuedBlock& b) { return b.queue == queue; });
}
