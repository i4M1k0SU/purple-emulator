// Part of core/src/bridge/objc_bridge.mm: the stall watch, wake-ups, and pumpThreads().
// The ten most-sent selectors since this was last asked, and the count started
// again. Shared by the two reports that find a guest going round: one that is
// executing without drawing, and one whose main thread has not come back.
void ObjCBridge::reportSendsSinceLast() {
    BridgeSection section(*this);
    std::vector<std::pair<uint64_t, std::string>> top;
    for (auto& kv : selector_counts_)
        top.emplace_back(kv.second, sendName(kv.first));
    selector_counts_.clear();
    // How long the list covers, said with it. It is started again only here,
    // so a session's first report counts from its start: one named the two
    // messages of a film that had ended ten seconds before as what a stalled
    // guest was sending.
    const double now = CFAbsoluteTimeGetCurrent();
    const double since = sends_counted_since_;
    sends_counted_since_ = now;
    std::sort(top.rbegin(), top.rend());
    std::string line;
    for (size_t k = 0; k < top.size() && k < 10; ++k) {
        line += (k ? ", " : "");
        line += top[k].second + " x" + std::to_string(top[k].first);
    }
    if (line.empty()) return;
    if (since > 0.0) {
        NSLog(@"ios32:   it is sending %s (counted over the last %.0f s)",
              line.c_str(), now - since);
    } else {
        NSLog(@"ios32:   it is sending %s (counted since the session began)",
              line.c_str());
    }
}

// Says where a stuck app is stuck, from the one thread that can still speak.
//
// Every stall this emulator has had so far reported itself from inside the
// guest -- the runaway counter, the livelock breaker, the bridge wait -- and
// all three need the guest to keep making bridge calls. A guest that stops
// making them produces a log that simply stops, with nothing on the last line
// to say so: one run ended
//
//     enumerate __NSArrayI_Transfer -> 0 item(s)
//
// and then nothing, for ever, with the app unresponsive and eventually killed.
// There was no fact in the file about which of the two it was -- the guest
// spinning, or the main thread blocked -- and those want opposite fixes.
//
// So this watches from outside. It takes nothing, decides nothing and touches
// only atomics; what it produces is one line every few seconds naming the two
// things that separate the cases: whether the guest's step count is still
// climbing, and what the last callback into it was.
void ObjCBridge::startStallWatch() {
#if TARGET_OS_IPHONE
    if (stall_watch_.joinable()) return;
    // The heartbeat is a timer on the main run loop, and it has to be: the
    // question is "can the main thread still run work", and only work that
    // actually runs there can answer it. The before-waiting observer was tried
    // and is the wrong instrument -- an app sitting idle with nothing to do
    // stops turning its loop, so a perfectly healthy launcher reported itself
    // stalled every five seconds. A timer fires whether or not anything else
    // is happening, and cannot fire at all if the thread is blocked.
    if (!heartbeat_timer_) {
        // A dispatch timer on the main queue rather than a CFRunLoopTimer: a
        // run loop timer added from the launch thread fired twice and then
        // stopped, which is worse than useless in a stall detector -- it
        // reported a healthy app as hung for ever. The main queue is drained by
        // the main thread and by nothing else, so a tick that arrives proves
        // exactly what is being asked, and one that does not proves the
        // opposite.
        dispatch_source_t beat = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(beat, DISPATCH_TIME_NOW, NSEC_PER_SEC,
                                  NSEC_PER_SEC / 4);
        dispatch_source_set_event_handler(beat, ^{
            main_loop_turns_.fetch_add(1, std::memory_order_relaxed);
        });
        dispatch_resume(beat);
        heartbeat_timer_ = (void*)CFBridgingRetain(beat);
    }
    stall_watch_ = std::thread([this] {
        pthread_setname_np("ios32.stall");
        uint64_t last_turns = 0;
        uint64_t last_steps = 0;
        // And the traps taken, which move when the steps cannot: see trap_seq_.
        uint64_t last_traps = 0;
        // ...and the main context's own, which the verdict is about: see
        // main_trap_seq_.
        uint64_t last_main_traps = 0;
        // When last_steps was taken, so the count below is said over the time
        // it covers: the watch speaks every few seconds, not every second.
        double last_steps_at = 0.0;
        double quiet_since = 0.0;
        // See the spin check below.
        uint64_t spin_steps = 0, spin_asks = 0;
        double spin_since = 0.0, spin_said = 0.0;
        double said_at = 0.0;
        // When the CPU census was last taken in this session; see cpuCensus.
        double census_at = 0.0;
        while (!stall_watch_stop_.load(std::memory_order_relaxed)) {
            // A second between looks, cut short by the stop. See
            // stall_watch_wake_: the teardown joins this thread, and a sleep
            // nobody can interrupt is paid for by every close.
            {
                std::unique_lock<std::mutex> lock(stall_watch_mu_);
                stall_watch_wake_.wait_for(lock, std::chrono::seconds(1), [this] {
                    return stall_watch_stop_.load(std::memory_order_relaxed);
                });
            }
            if (stall_watch_stop_.load(std::memory_order_relaxed)) break;
            const uint64_t turns = main_loop_turns_.load(std::memory_order_relaxed);
            const double now = CFAbsoluteTimeGetCurrent();
            // Checked before the main-loop test below, and not after it.
            //
            // That test returns early whenever the run loop has turned, which
            // for this symptom it always has: the app is responsive, the run
            // loop spins, and the guest is the only thing that is stuck. Put
            // after it, this never ran once.
            //
            // The progress line, on a clock as well as on a count.
            //
            // logProgress is called from the callback trampoline every five
            // hundred entries and from nowhere else, so a guest whose game
            // loop is on a thread of its own never reaches it: the one line
            // that says whether the guest is alive was silent for exactly the
            // apps that make the question worth asking. Eleven of twenty-two
            // staged apps came back "quiet" from a sweep that read it, and two
            // of them were at 1.4 and 1.5 million steps at the time -- the
            // per-thread dump had the real number and the line anybody reads
            // first said nothing at all.
            //
            // Only when the count has not just printed one, so an app that
            // does make callbacks reads exactly as it did before.
            if (session_live_.load(std::memory_order_relaxed) && !shut_down_ &&
                now - g_last_progress_at.load(std::memory_order_relaxed) >=
                    kProgressWatchEvery) {
                logProgress(g_trampoline_calls);
            }
            // And which host thread spent the processor, on the same clock:
            // every kCpuCensusEvery seconds of a session, from this thread,
            // which is nobody's but the watch's. The first of a session is
            // taken and not said: it would be a census of the launcher
            // since the session before.
            if (session_live_.load(std::memory_order_relaxed) && !shut_down_) {
                if (census_at == 0.0) {
                    (void)cpuCensus();
                    census_at = now;
                } else if (now - census_at >= kCpuCensusEvery) {
                    logCpuCensus();
                    census_at = now;
                }
            } else {
                census_at = 0.0;
            }

            // A guest that is executing and asking for nothing.
            //
            // The watch below reports the opposite -- a main loop that has
            // stopped turning -- and says nothing about this, because the main
            // loop is fine: the run loop spins, the app is responsive, and the
            // guest is somewhere inside its own code going round. A guest can do
            // it after its title screen: guest steps climbing by millions a
            // second, GL calls frozen, and not one message sent. Nothing in the
            // log could say where, so the pc of every interpreter that is
            // running is what this reports. Their addresses are the guest's
            // own, so they can be looked up in the binary.
            {
                const uint64_t steps = guest_steps_;
                if (!session_live_.load(std::memory_order_relaxed) || shut_down_)
                    spin_since = 0.0;
                // GL calls alone, and not messages.
                //
                // A guest going round its own loop still sends the odd message
                // -- one asks its scene manager for the orientation every few
                // seconds -- and counting those reset the window before it
                // could ever close. What the symptom actually is, is a guest
                // that is executing and not drawing.
                const uint64_t asks = gles_.calls();
                // And a guest that has drawn at least once, because "it stopped
                // drawing" presupposes that it started. A guest that draws
                // through UIKit alone never makes a GL call in its life, so
                // this fired on it for ever and said nothing: two such apps
                // reported fourteen and thirteen times in one sweep, both with
                // `0 GL calls` in the same log, both perfectly healthy and
                // waiting for a finger.
                if (steps != spin_steps && asks == spin_asks && asks > 0) {
                    if (spin_since == 0.0) spin_since = now;
                    else if (now - spin_since >= kSpinWatchAfter &&
                             now - spin_said >= kStallWatchEvery) {
                        spin_said = now;
                        std::string where;
                        for (const GuestThread& t : threads_) {
                            if (!t.interpreter || t.done) continue;
                            char buf[32];
                            snprintf(buf, sizeof buf, "%s%#x",
                                     where.empty() ? "" : ", ",
                                     t.interpreter->cpu().pc());
                            where += buf;
                        }
                        // The last pc a bridge call was made from, which is
                        // where the guest is when it has no thread of its own
                        // -- a callback on a framework's thread runs on an
                        // interpreter this list does not hold.
                        // The name is what a reader can act on; the address
                        // is what they can look up.
                        const uint32_t idx =
                            last_trap_import_.load(std::memory_order_relaxed);
                        const char* name =
                            idx < loader_.imports().size()
                                ? loader_.imports()[idx].symbol.c_str()
                                : "?";
                        // The most-sent selectors since the last report, which
                        // is what says what the loop is made of.
                        reportSendsSinceLast();
                        char last[128];
                        snprintf(last, sizeof last, "last asked for %s from %#x",
                                 name,
                                 last_trap_pc_.load(std::memory_order_relaxed));
                        NSLog(@"ios32: the guest has run %llu steps in %.0f s "
                              @"without a single GL call; it is looping inside "
                              @"its own code at pc %s (%s)",
                              (unsigned long long)(steps - spin_steps),
                              now - spin_since,
                              where.empty() ? "(no guest thread of its own)"
                                            : where.c_str(),
                              last);
                    }
                } else {
                    spin_since = 0.0;
                }
                spin_steps = steps;
                spin_asks = asks;
            }
            if (turns != last_turns) {
                last_turns = turns;
                quiet_since = now;
                said_at = 0.0;
                last_steps = guest_steps_ + slice_steps_.load(std::memory_order_relaxed);
                last_traps = trap_seq_.load(std::memory_order_relaxed);
                last_main_traps = main_trap_seq_.load(std::memory_order_relaxed);
                last_steps_at = now;
                continue;
            }
            if (!session_live_.load(std::memory_order_relaxed) || shut_down_) continue;
            if (quiet_since == 0.0) { quiet_since = now; continue; }
            const double quiet = now - quiet_since;
            if (quiet < kStallWatchAfter) continue;
            if (said_at != 0.0 && now - said_at < kStallWatchEvery) continue;
            said_at = now;
            // Both counts, so that a call still running counts as running; the
            // sum counts a long call twice once it returns, which makes the
            // number generous and leaves "did it move" exact.
            const uint64_t steps =
                guest_steps_ + slice_steps_.load(std::memory_order_relaxed);
            // And the traps, because both of those are added to only where a
            // slice or a call ends. A guest loop that sends a message every
            // few instructions ends neither -- each run stops at the trap and
            // goes back in -- so a main thread that spent thirty-nine seconds
            // going round one had every line here say "0 steps ... blocked,
            // not looping" about a guest that was doing nothing else.
            const uint64_t traps = trap_seq_.load(std::memory_order_relaxed);
            // The main context's share of them. What the guest is called is
            // judged by these: the line is about a main thread that has not
            // come back, and a thread of the guest's own that polls beside a
            // main thread standing in a framework's wait takes traps by the
            // million without the main one going round anything. `moved`
            // stays every thread's, since it only ever keeps a turn where it
            // is.
            const uint64_t main_traps = main_trap_seq_.load(std::memory_order_relaxed);
            const bool moved = steps != last_steps || traps != last_traps;
            const char* holder = turn_holder_.load(std::memory_order_relaxed);
            const double held = turn_held_since_.load(std::memory_order_relaxed);
            const uint64_t owner = turn_owner_tid_.load(std::memory_order_relaxed);
            // The turn is reported as held or as free, which are different
            // findings and used to read the same. Every one of the three
            // fields below is cleared when the turn is given back, so a name
            // here is a name of something that has it now.
            NSLog(@"ios32: the main thread has not returned to its run loop for "
                  @"%.0f s (heartbeat %llu). The guest has run %llu steps and "
                  @"taken %llu traps in the last %.0f s, so it is %s. %llu of "
                  @"those traps were the main thread's. %d calls "
                  @"into it are in flight; "
                  @"the turn is %s%s%s for %.0f s on thread %llu; the "
                  @"bridge was last entered by thread %llu.",
                  quiet, (unsigned long long)turns,
                  (unsigned long long)(steps - last_steps),
                  (unsigned long long)(traps - last_traps),
                  last_steps_at > 0.0 ? now - last_steps_at : quiet,
                  stallVerdict(steps - last_steps, main_traps - last_main_traps),
                  (unsigned long long)(main_traps - last_main_traps),
                  depth_.load(std::memory_order_relaxed),
                  // No name is not nobody: a turn taken back after a loan
                  // by a call that never had one -- the body of a thread, the
                  // launch -- has an owner and nothing to call it.
                  holder ? "held for " : owner ? "held by an unnamed call" : "free",
                  holder ? holder : "",
                  holder || owner ? "" : " (nobody has it)",
                  held > 0 ? now - held : 0.0,
                  (unsigned long long)owner,
                  (unsigned long long)bridge_owner_.load(std::memory_order_relaxed));
            reportTrapsSinceLast();
            // And the releases it was declined, which a guest going round
            // `while ([o retainCount] > 1) [o release];` is made of.
            reportDeclinedReleases();
            // And what it is sending, when it is going round: the traps above
            // are named by symbol, and for a loop made of messages that is
            // _objc_msgSend six times over. The same message a hundred
            // thousand times is the finding. Only when traps are moving,
            // because the list is the bridge's and is read under its lock --
            // and a guest that takes traps is a guest that lets go of it.
            if (traps != last_traps) reportSendsSinceLast();
            // And where it is, which the line above stops one question short
            // of. "Blocked, not looping" names the symptom; what a reader can
            // act on is the call the guest is inside and the pc it is standing
            // at. The spin branch above already reports both for the opposite
            // symptom -- a guest going round its own loop -- and this branch,
            // which is the one that fires when an app will not start, reported
            // neither. A player loop not returning read exactly like anything
            // else not returning.
            //
            // A step count near zero rather than at zero still counts as stuck:
            // a stalled guest is not silent, because whatever timers the pump
            // is still running keep a few hundred steps a second going, and
            // three hundred is not a thread that is working.
            {
                const uint32_t idx =
                    main_trap_import_.load(std::memory_order_relaxed);
                // Named where the pc is a trap, which is where a parked
                // thread's pc always is: a guest thread waiting on anything
                // sits on the trap it asked from, slice after slice, so a bare
                // address says only "still there" while the symbol says what
                // it is still there for. Three threads at one address is a
                // fact; three threads in pthread_cond_wait is a diagnosis.
                std::string where;
                // And the ones that are over, by where each began. "No thread
                // of its own" was the line for a guest that never made one
                // and for a guest whose only worker had already ended, and
                // the second is a finding: a main context waiting on a queue
                // a thread was started to empty is waiting on that thread.
                // Not the ones a queue's block ran on, which end as a matter
                // of course.
                size_t ended_n = 0;
                std::string ended;
                for (const GuestThread& t : threads_) {
                    if (t.done && t.start && !t.queue) {
                        if (++ended_n <= 4) {
                            char from[24];
                            snprintf(from, sizeof from, "%s%#x",
                                     ended.empty() ? "" : ", ", t.start);
                            ended += from;
                        }
                        continue;
                    }
                    if (!t.interpreter || t.done) continue;
                    const uint32_t pc = t.interpreter->cpu().pc();
                    char buf[128];
                    const char* what = nullptr;
                    if (Loader::isTrap(pc)) {
                        const uint32_t i = loader_.importIndexForTrap(pc);
                        if (i < loader_.imports().size())
                            what = loader_.imports()[i].symbol.c_str();
                    }
                    if (what && t.wait_sem) {
                        // With the thing it is waiting on, which is the half
                        // that makes the summaries below usable: a name says
                        // what kind of wait, and the port or address says
                        // which of the two dozen.
                        snprintf(buf, sizeof buf, "%s%s(%u)",
                                 where.empty() ? "" : ", ", what, t.wait_sem);
                    } else if (what && t.wait_cond) {
                        snprintf(buf, sizeof buf, "%s%s(%#x)",
                                 where.empty() ? "" : ", ", what, t.wait_cond);
                    } else if (what) {
                        snprintf(buf, sizeof buf, "%s%s", where.empty() ? "" : ", ",
                                 what);
                    } else {
                        snprintf(buf, sizeof buf, "%s%#x", where.empty() ? "" : ", ",
                                 pc);
                    }
                    where += buf;
                }
                if (where.empty() && ended_n) {
                    where = std::to_string(ended_n) + " thread(s) ended (from " +
                            ended + (ended_n > 4 ? ", ..." : "") + ")";
                }
                // The main context's own last trap, not the last one anybody
                // took: the turn holder is what a stall is about, and a
                // worker's trap read as the holder's is worse than no answer.
                NSLog(@"ios32:   the main context last asked for %s from %#x; "
                      @"its own threads are at %s",
                      idx < loader_.imports().size()
                          ? loader_.imports()[idx].symbol.c_str()
                          : "?",
                      main_trap_pc_.load(std::memory_order_relaxed),
                      where.empty() ? "(no thread of its own)" : where.c_str());
                // The main context's call, by the same walk as each thread's
                // below. A guest can stand in -[NSCondition wait] for minutes,
                // and the trap alone says only that some BFTask is being waited
                // for on the main thread -- not which of the forty places in
                // Parse and Bolts that wait was asked from.
                NSLog(@"ios32:   the main context is in a guest call%s",
                      guestCallChain(main_trap_fp_.load(std::memory_order_relaxed)).c_str());
                // And what the things they are waiting on hold. A thread
                // asleep on a semaphore at zero is waiting for a post that has
                // not come; one asleep on a port that is not in the list at
                // all is waiting on something nothing ever made. Same symptom,
                // different bug, and the line above cannot tell them apart.
                NSLog(@"ios32:   %s", libc_.semaphoreSummary().c_str());
                NSLog(@"ios32:   %s", libc_.condSummary().c_str());
                // And who each of them is. The summary above names the trap a
                // thread is standing on, which is the leaf of its call and
                // says nothing about what the thread is *for*: seven threads
                // reading `_bsearch, _usleep, _semaphore_wait(2)` are seven
                // anonymous threads. The frame chain names the whole call, and
                // it is what turned the main context's own line from
                // "_pthread_mutex_lock" into PlayerLoadFirstLevel waiting on
                // the preload manager. Same walk, same reason -- see
                // guestCallChain, and the nested-call report that uses it.
                //
                // Read from a thread that is still running, so a frame pointer
                // may be caught mid-prologue: the walk checks every step and
                // ends rather than faults, and a chain that comes back short
                // is a chain read at a bad moment and not a finding.
                for (size_t slot = 0; slot < threads_.size() && slot < 12;
                     ++slot) {
                    const GuestThread& t = threads_[slot];
                    if (!t.interpreter || t.done) continue;
                    const uint32_t pc = t.interpreter->cpu().pc();
                    const char* what = nullptr;
                    if (Loader::isTrap(pc)) {
                        const uint32_t i = loader_.importIndexForTrap(pc);
                        if (i < loader_.imports().size())
                            what = loader_.imports()[i].symbol.c_str();
                    }
                    // The sp and the stack it was given, because the two are
                    // not always the same region: a callback delivered to a
                    // guest thread runs on a call slice, and a collector that
                    // registered this thread's own stack then pairs an sp in
                    // the slice area with a bound in the thread's stack. That
                    // bound was in the malloc arena once, above everything, and
                    // the scan between them ran into unmapped memory; it is
                    // below the slices now (see kGuestThreadStackTop), so the
                    // pair is low above high and scans nothing -- which leaves
                    // the callback's frames unscanned, with no line of its own
                    // anywhere. So the line is here.
                    NSLog(@"ios32:   guest thread %zu (started at %#x) is at %s"
                          @" (pc %#x, called from %#x, sp %#x in stack %#x+%#x)%s",
                          slot, t.start, what ? what : "guest code", pc,
                          t.interpreter->cpu().lr() & ~1u, t.interpreter->cpu().sp(),
                          t.stack_base, kGuestThreadStackSize,
                          guestCallChain(t.interpreter->cpu().r[7]).c_str());
                }
            }
            // Reported first, then acted on: the line above is the evidence for
            // what the next one does. Asked whether or not the guest moved,
            // because the question is no longer about the guest: the turn is
            // taken back from a thread that is not in the process and from no
            // other, and a thread of the guest's on a host thread of its own
            // keeps the counts moving beside a turn nobody will ever return.
            reclaimTurnFromGoneThread(held > 0 ? now - held : 0.0, moved);
            last_steps = steps;
            last_traps = traps;
            last_main_traps = main_traps;
            last_steps_at = now;
        }
    });
#endif
}

void ObjCBridge::stopStallWatch() {
    // Set under the watch's own mutex, so the flag cannot land between its
    // test of the predicate and its going to sleep -- a wake that would be
    // missed, and the whole second paid after all.
    {
        std::lock_guard<std::mutex> lock(stall_watch_mu_);
        stall_watch_stop_.store(true, std::memory_order_relaxed);
    }
    stall_watch_wake_.notify_all();
    if (stall_watch_.joinable()) stall_watch_.join();
#if TARGET_OS_IPHONE
    if (heartbeat_timer_) {
        dispatch_source_t beat = (__bridge dispatch_source_t)heartbeat_timer_;
        dispatch_source_cancel(beat);
        CFRelease(heartbeat_timer_);
        heartbeat_timer_ = nullptr;
    }
#endif
}

void ObjCBridge::armWakeAt(double at) {
    if (!idle_timer_) {
        // The handler is empty on purpose: firing wakes the run loop, and the
        // before-waiting observer runs the pump on the way back to sleep. The
        // huge interval keeps the timer valid so it can be re-armed forever.
        CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, at, 1.0e9, 0, 0, ^(CFRunLoopTimerRef) {});
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
        idle_timer_ = timer;
        return;
    }
    CFRunLoopTimerSetNextFireDate(static_cast<CFRunLoopTimerRef>(idle_timer_),
                                  at);
}

void ObjCBridge::armIdleWake() {
    // The earliest deadline any parked thread is waiting out. Plain waits need
    // no clock: only a signal moves them, and every possible signaller is
    // itself scheduled by frame callbacks or this timer.
    double earliest = 0.0;
    for (const GuestThread& t : threads_)
        if (!t.done && t.wait_cond && t.wait_deadline > 0.0 &&
            (earliest == 0.0 || t.wait_deadline < earliest))
            earliest = t.wait_deadline;
    if (earliest == 0.0) return;
    CFAbsoluteTime at = earliest - kCFAbsoluteTimeIntervalSince1970;
    const CFAbsoluteTime floor = CFAbsoluteTimeGetCurrent() + 0.001;
    if (at < floor) at = floor;
    armWakeAt(at);
}

void ObjCBridge::reportThreadStop(const GuestThread& t, StopReason r) {
    // The registers, for the same reason the callback path prints them: a
    // fault address on its own says which offset was added, not which pointer
    // it was added to, and the pointer is the question. A vtable dispatch
    // through a zeroed object faults at the method's slot offset and looks
    // like a null dereference of something else entirely.
    //
    // Said as fully as it can be, because the thread is gone after this and
    // there is no second chance to ask.
    CpuState& fc = t.interpreter->cpu();
    // Only a fault touched anything. An instruction that was not run is named: BKPT is
    // the guest's own, a check of its that failed, and not one the interpreter lacks.
    char what[96] = "";
    if (r == StopReason::MemoryFault) {
        const uint32_t at = t.interpreter->faultAddr();
        snprintf(what, sizeof what, " touching %#x%s", at, nullPoisonNote(at));
    } else if (r == StopReason::UnsupportedOp || r == StopReason::SimdNotLowered) {
        const Record* const rec = t.interpreter->stopRecord();
        snprintf(what, sizeof what, " (%s)", rec ? irOpName(rec->op) : "?");
    }
    NSLog(@"ios32: guest thread stopped: %s at %#x%s "
          @"(sp %#x lr %#x; r0=%#x r1=%#x r2=%#x r3=%#x r4=%#x r12=%#x)",
          stopReasonName(r), t.interpreter->stopPc(), what, fc.sp(), fc.lr(), fc.r[0], fc.r[1], fc.r[2], fc.r[3],
          fc.r[4], fc.r[12]);
    // And what the pointer it died on actually contains. An object whose first
    // word is zero is either freed memory that has been handed out and
    // cleared, or memory that was never an object; the words after it say
    // which, and the thread is gone and its heap moves on.
    for (uint32_t base : {fc.r[0], fc.r[4]}) {
        if (base < 0x1000u || base > 0xF0000000u) continue;
        // And mapped, with the whole window inside one region. A range check
        // is not a mapping check: 0xdead007c passes the bounds above and is
        // not guest memory, so reading it is a read of base-plus-that on the
        // host, which faults where nothing catches it: a register holding a
        // poison word, and the report of the guest's death takes the launcher
        // with it.
        if (!memory_.isMapped(base) ||
            static_cast<uint64_t>(base) + 0x20 > memory_.regionEnd(base)) {
            NSLog(@"ios32:   [%#x] is not mapped guest memory", base);
            continue;
        }
        char line[256];
        int n = snprintf(line, sizeof line, "ios32:   [%#x]", base);
        for (uint32_t o = 0; o < 0x20 && n < 220; o += 4) {
            n += snprintf(line + n, sizeof line - n, " %08x",
                          memory_.read<uint32_t>(base + o));
        }
        NSLog(@"%s", line);
    }
}

void ObjCBridge::pumpThreads(bool paced, bool main_too) {
    // The queues, the sources and the pumping_ latch are bridge state like
    // any other, and the idle observer calls this from the run loop, which is
    // a host thread that need hold nothing.
    BridgeSection section(*this);
    // died_ alongside shut_down_ because the idle observer keeps calling this
    // one from the run loop, and a session that has died is waiting to be
    // taken away rather than to be given more work.
    if (shut_down_ || died_ || pumping_) return;
    // Queued blocks and a camera frame are guest work too, and a guest with no
    // threads of its own still has to get them run.
    // An armed timer source counts as well, and it is the one kind of guest
    // work that is *not* already represented by something in this list: a
    // repeating timer whose handler has been run and not yet re-queued leaves
    // the FIFO empty between ticks, so a session whose only guest work is a
    // timer would decline every pump and the timer would never tick again.
    if (threads_.empty() && queued_blocks_.empty() && host_work_.empty() &&
        !camera_delegate_ && !haveLiveSources() && !deferredBlockReleasesWaiting()) {
        return;
    }
    // Rate-limited, in wall time: pumps closer together than kPumpInterval
    // just decline -- there are dozens of pump sites per frame. (It was
    // time-boxed too, by a budget the cooperative scheduler's bites of guest
    // threads were cut to; see docs/threads.md.)
    constexpr double kPumpInterval = 0.002;
    const double now = CFAbsoluteTimeGetCurrent();
    if (paced && now - last_pump_time_ < kPumpInterval) return;
    last_pump_time_ = now;
    // There used to be a fourth test here -- decline while the main context is
    // inside a guest critical section -- and it is gone, because the mutex
    // itself protects the section now: a thread that wants it waits on it
    // rather than walking into it. It was a silent starvation source besides:
    // the rate-limit token above was spent before the test.
    pumping_ = true;
    // And on this thread's own count, which is what its offers read. Counted
    // down wherever this returns; the latch is put back at the end.
    std::optional<PumpHere> pump_here(std::in_place);
    // The guest work that is not a thread. Here rather than at each of the
    // pump's callers because this is the one place that has already decided
    // the moment is safe: not re-entrant and not more often than the pump
    // interval.
    pumpDispatchSources();
    runQueuedBlocks();
    runHostWork();
    // And the releases of the guest's blocks that came where the guest could
    // not be entered, in the order they came. See block_counts.mm.
    runDeferredBlockReleases();
    deliverCameraFrame();
    // Two contexts can each wait on the other for ever, politely. Saying so
    // periodically, with where each side is, is the difference between a hang
    // and a diagnosis.
    // Reported on a clock rather than a count. A pump budget of every 200000
    // was never once reached -- three minutes of running produces about four
    // thousand -- so the one diagnostic written for a stalled frame could not
    // fire during one. Twenty seconds of continuous pumping is a stall by any
    // measure, and outside one the report costs nothing because the clock is
    // only read every 512 pumps.
    ++pumps_;
    // IOS32_THREADSTATE=1 turns the stall report into a two-second heartbeat.
    // The stall threshold answers "is it wedged"; the heartbeat answers "what
    // is everyone doing while it is merely slow", which is a different
    // question about the same information.
    static const bool always_report = getenv("IOS32_THREADSTATE") != nullptr;
    bool report = false;
    if (pumps_ % 512 == 0) {
        double now = CFAbsoluteTimeGetCurrent();
        if (last_pump_report_ == 0.0) {
            last_pump_report_ = now;
        } else if (now - last_pump_report_ >= (always_report ? 2.0 : 20.0)) {
            last_pump_report_ = now;
            report = true;
        }
    }
    // And once after a frame that took a person's notice, which is the moment
    // the census was written for and the one it could never be asked at. A
    // guest at two thirds of a frame a second is not wedged, so the stall
    // threshold never fires; twenty seconds apart, the heartbeat lands wherever
    // it lands. See noteFrameCost, which sets this: a frame that took two
    // seconds while the guest ran eight hundred thousand instructions is a
    // guest waiting for something, and the something is in these lines.
    if (report_after_frame_) {
        report_after_frame_ = false;
        last_pump_report_ = CFAbsoluteTimeGetCurrent();
        report = true;
    }
    if (report) {
        // A pc in the trap page says nothing on its own; the symbol says which
        // call each side is parked in.
        auto where = [&](uint32_t pc) -> std::string {
            char buf[96];
            uint32_t idx = loader_.importIndexForTrap(pc);
            if (idx < loader_.imports().size()) {
                snprintf(buf, sizeof buf, "%#x (%s)", pc,
                         loader_.imports()[idx].symbol.c_str());
            } else {
                snprintf(buf, sizeof buf, "%#x", pc);
            }
            return buf;
        };
        NSLog(@"ios32: %llu thread pumps; main at %s", (unsigned long long)pumps_,
              current_ ? where(current_->cpu().pc()).c_str() : "?");
        // Beside the waits below, because it changes how they read: where
        // these are counted, a real-time thread asleep on a condition was
        // waited for before the condition was signalled, and one that is
        // running while the main context stands still may be what it is
        // standing for. See rtWait.
        if (rt_handoffs_ || rt_waits_ || rt_expiries_) {
            NSLog(@"ios32: real-time threads: %llu hand-overs to one just "
                  @"woken, %llu waits for one still running, %llu of them out "
                  @"of time",
                  (unsigned long long)rt_handoffs_,
                  (unsigned long long)rt_waits_,
                  (unsigned long long)rt_expiries_);
        }
        for (size_t i = 0; i < threads_.size(); ++i) {
            const GuestThread& t = threads_[i];
            // A thread parked on a condition variable has two ways of never
            // waking, and they need completely different fixes: nobody is
            // signalling it, or the signals are arriving and the wake-up is not
            // seeing them. Printing the generation it went to sleep on next to
            // the generation the variable is at now separates the two on sight.
            std::string cond;
            if (t.wait_cond) {
                char buf[96];
                snprintf(buf, sizeof buf, " waiting on cond %#x, slept at gen %llu, now %llu",
                         t.wait_cond, (unsigned long long)t.wait_gen,
                         (unsigned long long)libc_.condGeneration(t.wait_cond));
                cond = buf;
            }
            // The same two failure modes a condition variable has, and until
            // now the same silence about which one this is: a semaphore
            // nobody posts and a semaphore whose posts are being taken by
            // somebody else look identical from a parked thread. The count is
            // what tells them apart -- and a semaphore that has been unlinked
            // is gone from the table entirely, which is a third thing again.
            if (t.wait_sem) {
                char buf[96];
                if (libc_.semaphoreKnown(t.wait_sem)) {
                    snprintf(buf, sizeof buf, " waiting on semaphore %u, count %d",
                             t.wait_sem, libc_.semaphoreValue(t.wait_sem));
                } else {
                    snprintf(buf, sizeof buf, " waiting on semaphore %u, which is gone",
                             t.wait_sem);
                }
                cond += buf;
            }
            // Cumulative steps, because "where" alone cannot separate a
            // thread that is parked from one that is grinding: two heartbeats
            // apart, the delta is a rate.
            // A hosted thread is read while it is running, so its pc and
            // its step count are a snapshot of a moving machine rather than a
            // consistent pair -- which is what a heartbeat wants and all it
            // has ever been. The alternative is a register file that is
            // atomic, and that would be paid for by every guest instruction
            // in the process to make one log line tidy.
            // And where it began, which is the only thing that tells five
            // parked threads apart. A runtime starts its finalizer, its
            // collector and its workers from different functions and they are
            // waiting on each other; "thread 2 is in _semaphore_wait" says
            // nothing about which side of that handshake is missing, and
            // "thread 2 started at" an address can be looked up in the binary.
            // A slot with no interpreter has no pc and no counts either. It
            // is not a thread the guest made -- it is a host thread the
            // bridge was lent for a callback -- so it is named as one rather
            // than described as one.
            // And what its sleeps cost it, when it takes any. A thread that
            // paces itself with usleep gets the rate it asked for only if a
            // turn is there when the delay is over; the average lateness is
            // the difference between the rate it asked for and the rate it
            // actually runs at, and on a guest whose audio is decoded on those
            // ticks that difference is heard.
            char slept[96] = "";
            if (t.sleeps) {
                snprintf(slept, sizeof slept,
                         ", %llu sleeps late by %.1f ms on average, worst %.0f",
                         (unsigned long long)t.sleeps,
                         t.slept_late * 1000.0 / t.sleeps, t.worst_late * 1000.0);
            }
            NSLog(@"ios32:   thread %zu from %#x at %s%s%s%s, %llu steps, "
                  @"%llu fills%s", i, t.start,
                  t.interpreter ? where(t.interpreter->cpu().pc()).c_str()
                           : "a host thread the bridge does not own",
                  t.done ? " (done)" : "",
                  t.hosted ? " (on its own host thread)" : "",
                  cond.c_str(), (unsigned long long)t.stepsSoFar(),
                  (unsigned long long)(t.interpreter ? t.interpreter->fuel_fills_ : 0),
                  slept);
        }
        // Which condition variables have ever been signalled, and how often.
        // A variable a thread is asleep on that is absent here has never been
        // signalled once.
        NSLog(@"ios32:   %s; fuel-outs %llu", libc_.condSummary().c_str(),
              (unsigned long long)ios32_fuel_outs);
        NSLog(@"ios32:   %llu freads, %llu bytes read", (unsigned long long)libc_.freads(),
              (unsigned long long)libc_.freadBytes());
    }
    pump_here.reset();
    pumping_ = false;
    // The main queue's blocks last, and outside the pump: at the run loop each
    // is a call of the main thread's like any callback, as the ones serveMainQueue
    // runs are. Inside it a sleep in such a block came back at once, so that one
    // that gave its worker a second and a half to end gave it three milliseconds.
    if (main_too) runQueuedBlocks(false, true);
}

namespace {

// A -dealloc's window, opened for as long as the guest is inside one. See
// ObjCBridge::deallocating.
struct DeallocScope {
    ObjCBridge& b;
    const void* obj;
    DeallocScope(ObjCBridge& bridge, const void* o) : b(bridge), obj(o) {
        b.enterDealloc(obj);
    }
    ~DeallocScope() { b.leaveDealloc(obj); }
    DeallocScope(const DeallocScope&) = delete;
    DeallocScope& operator=(const DeallocScope&) = delete;
};
