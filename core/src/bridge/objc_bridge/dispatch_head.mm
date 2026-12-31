// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody's opening: the imports answered before anything else, the trap histogram, and a guest thread's sleeps.
    // Before anything can answer it: this is the count of traps taken, not of
    // traps that went the long way. See trap_seq_.
    trap_seq_.store(trap_seq_.load(std::memory_order_relaxed) + 1,
                    std::memory_order_relaxed);
    // A stdio call's stream lock, let go of on the way out of this function
    // whichever return is taken -- after the section below, which it is
    // declared ahead of -- including one that leaves the call to be made
    // again, which takes the lock again then. See takeStreamLock.
    struct StreamHold {
        ObjCBridge& bridge;
        Interpreter& interpreter;
        uint32_t stream = 0;
        ~StreamHold() {
            if (__builtin_expect(stream != 0, 0)) bridge.dropStreamLock(interpreter, stream);
        }
    } stream_hold{*this, interpreter};
    if (const void* sync = cxxSyncAliasFor(import_index)) {
        if (!isStreamCall(sync)) return dispatchCxxSync(interpreter, sync);
        // A stdio call, which takes its stream's lock once the guest has
        // locked a stream itself. Until then this is the one load it costs.
        if (__builtin_expect(stream_locks_.load(std::memory_order_relaxed), 0)) {
            BridgeResult waited;
            if (!takeStreamLock(interpreter, sync, &stream_hold.stream, &waited)) return waited;
        }
    }
    last_trap_pc_.store(interpreter.cpu().r[14], std::memory_order_relaxed);
    last_trap_import_.store(import_index, std::memory_order_relaxed);
    // And separately for the main context, which is the one a stall is about.
    if (!current_thread_) {
        main_trap_pc_.store(interpreter.cpu().r[14], std::memory_order_relaxed);
        main_trap_import_.store(import_index, std::memory_order_relaxed);
        main_trap_fp_.store(interpreter.cpu().r[7], std::memory_order_relaxed);
        main_trap_seq_.store(main_trap_seq_.load(std::memory_order_relaxed) + 1,
                             std::memory_order_relaxed);
    }
    // Which imports that interpreter may answer inside its own loop.
    //
    // Handed over here because this is the one door every interpreter comes
    // through -- a guest thread's, a nested one callGuest made for a callback,
    // a harness probe's -- so one predictable compare buys every one of them
    // without this side having to find where each was constructed. The first
    // trap an interpreter takes therefore always goes the long way, which is
    // one trap.
    //
    // Every pointer in it belongs to this bridge and outlives no session:
    // interpreter_fast_ and sym_hits_ are both built in the constructor (see
    // classifyImports), as long as the import table can get, and never
    // resized afterwards, and libc_ is a member. An
    // interpreter that outlived its bridge would be holding a dangling
    // reference to the Loader as well, which is already fatal.
    if (__builtin_expect(interpreter.fastImportsOwner() != this, 0) &&
        !interpreter_fast_.empty()) {
        FastImportTable t;
        t.owner = this;
        t.op = interpreter_fast_.data();
        t.count = static_cast<uint32_t>(interpreter_fast_.size());
        t.libc = &libc_;
        t.counting = &counting_traps_;
        t.hits = sym_hits_.data();
        t.rust = &import_table_;
        t.answer = &ObjCBridge::answerInLoop;
        t.bridge = this;
        interpreter.setFastImports(t);
    }
    // Every trap through this door, on this host thread, *plus* the ones that
    // never reached it. It decides one thing: which of them is sent the slow
    // way regardless of what it is, so that the pump below keeps its cadence now
    // that most traps do not reach it. See kDispatchPump. Thread-local because
    // the counter is read on a path that holds no lock -- and because a guest
    // thread spinning without sleeping should pump on its *own* trap count
    // rather than on one it shares with the main context, which is what it
    // always meant.
    //
    // takeFastTraps is the traps the interpreter answered in its loop since the
    // last one arrived here. They have to be in this count or the cadence is
    // measuring the wrong thing: for a Unity guest the SjLj pair is 100% of
    // every trap taken, so a pump that counted only what still arrives would
    // run fifty times less often through exactly the phase -- a 48-second
    // load -- where the other guest threads need their turns. Counted rather
    // than modulo'd for the same reason: the interpreter's count arrives in
    // jumps, and `% kDispatchPump` on a counter that jumps hits zero by luck.
    static thread_local uint64_t traps = 0;
    traps += 1 + interpreter.takeFastTraps();
    const bool slow = traps >= kDispatchPump;
    if (slow) traps = 0;
    // The fast path: the handful of symbols that answer without touching
    // anything another host thread can be inside. See classifyImports for the
    // list and the argument behind each entry; unlocked_ is empty until the
    // image is loaded, and an empty vector means "everything takes the lock".
    if (!slow && import_index < unlocked_.size()) {
        BridgeResult fast;
        if (dispatchUnlocked(interpreter, import_index, fast)) return fast;
    }
    // And the guest's own mutual exclusion, which is on neither list and was
    // the largest single trap left in the emulator: 199 ns a lock and 205 an
    // unlock, against malloc's 38 and ___umodsi3's 24, and a lock/unlock pair
    // 420 ns where the whole dispatch preamble is 20. An uncontended acquire
    // needs nothing this side keeps but the ownership entry, and that entry is
    // one atomic word -- 29 ns a pair. See fastGuestMutex: it declines
    // anything it cannot answer without the section, which is every contended
    // acquire and every wait.
    if (!slow && import_index < mutex_op_.size()) {
        BridgeResult fast;
        if (fastGuestMutex(interpreter, import_index, fast)) return fast;
    }
    // What the guest freed before this call may be somebody else's by the time
    // it asks for a block again, unless the call is malloc's own, one that makes
    // nothing or one of the small ones that come this way for the pump's sake. Of
    // a send msgSend says so once it is answered. See GuestHeap::again.
    if (!LibcBridge::leavesTheHeapToTheGuest(libcEntry(import_index)) &&
        (import_index >= makes_nothing_.size() || !makes_nothing_[import_index]) &&
        (import_index >= unlocked_.size() || unlocked_[import_index] == Unlocked::No))
        interpreter.freedJustNow().forget();
    // A Mach thread_suspend asked for on the main context, which has no thread
    // of its own to park in. It parks here: at the trap that brought it into
    // the bridge, where the interpreter's registers are exactly the guest's
    // own -- and before the section below is taken, because the thread that
    // asked for the stop has to be able to get in to read them.
    //
    // One predictable branch when the switch is off, which is the default.
    if (__builtin_expect(machThreadsHonest(), 0) && !current_thread_ &&
        main_suspends_.load(std::memory_order_acquire) > 0) {
        parkMainContext(interpreter);
    }
    // The signal count as this trap arrived, before the section, which can
    // take milliseconds to get while another context holds it: a condition
    // wait is registered inside, and must not sleep through a signal sent in
    // between. See GuestThread::trap_signals.
    if (GuestThread* arriving = current_thread_) arriving->trap_signals = libc_.condSignals();
    // The one door from guest code into the bridge, and so the place the
    // bridge's critical section begins. See ObjCBridge::enterBridge: free for
    // a caller already inside guest code, which is every callback; real for a
    // context that interpreted its way here on a host thread of its own.
    BridgeSection section(*this);
    // And the last thing done inside it, whichever of this function's
    // returns is taken: a guest thread says whether the trap left it in a
    // wait. See rtNoteTrap. Declared after the section so that it goes first.
    struct TrapNote {
        ObjCBridge& bridge;
        ~TrapNote() { bridge.rtNoteTrap(); }
    } trap_note{*this};
    BridgeResult r;
    if (import_index >= loader_.imports().size()) {
        r.error = "import index out of range";
        return r;
    }
    const Sym sym(loader_.imports()[import_index].symbol);  // see bridge_sym.h
    CpuState& cpu = interpreter.cpu();
    // A guest that waits by spinning on a mutex rather than sleeping never
    // reaches a yield point, and the queued work the pump runs never gets a
    // turn -- a sound library's file system does exactly this, 30 million
    // bridge calls deep. A bridge call is as much a safe point as a sleep is,
    // so pumping periodically here is what breaks the livelock.
    ++dispatches_;
    // Nothing is lent to hosted threads here any more, and nothing needs to
    // be: a callback holds the bridge only across the bridge calls themselves,
    // so a hosted thread's trap waits for one of those and not for the
    // callback. The window this used to open -- 250 microseconds every 4096
    // traps -- was a mitigation for the wide section and it is gone with it.
    if (!pumping_ && slow) pumpThreads();
    // A shim may call back into the guest; that nested run continues on this
    // interpreter's stack, so it has to know which one is active.
    current_ = &interpreter;
    // And the session-wide half of what that slot used to mean. Written here,
    // on the locked path, rather than at the top of dispatch: this is exactly
    // where `current_` was set before it was split, so callGuest's refusal
    // window is the one it always had -- and the flag belongs to the session,
    // so it must not be latched in anything that outlives one. The launcher
    // runs app after app in the same process.
    session_live_.store(true, std::memory_order_relaxed);

    // ---- sleeping, on a worker
    //
    // A sleep is the one place a thread states its own rate, and LibcBridge
    // answers every one of them by yielding the turn and returning at once.
    // On the main context that was the only possible answer while its pump
    // was what ran every other thread -- see below for what it is now -- but
    // on a worker it turned "run me every 10 ms" into "run me every time
    // round the pump" under the cooperative scheduler, and into a spin on a
    // host thread of its own. FMOD's stream thread is
    // paced that way (Thread::callback -> FMOD_OS_Time_Sleep(10)) and a census
    // of its bridge calls counted 223248 iterations in the two seconds that
    // should have held 200: a thousand times its own rate, 468 steps apiece,
    // 97% of every guest slice spent on a poll that found nothing.
    //
    // So a worker's sleep is honoured on the clock: park on the trap, as the
    // waits below do, until the delay actually elapses. Answered here rather
    // than in LibcBridge, and ahead of the route lookup that would send it
    // there, because only this side knows which context is running.
    //
    // Under a millisecond is left alone. A sleep that short is a yield hint
    // rather than a rate -- a guest's decoders may pace themselves in
    // microseconds and are entitled to every turn they can get -- and it is
    // below the pump's own cadence anyway, so honouring it would cost turns
    // and buy no accuracy.
    const auto& kSleepFor = kSleepForSymbol;  // see waitsOfImport
    // And sleep(3), in whole seconds, which was left out. A guest's
    // caches can evict on a thread whose body is sleep(evictionPeriod) and then a
    // fresh NSThread for the next round: answered at once, that was four
    // million threads in three minutes, two new handles each, until the guest
    // heap ran out and the launcher went with it.
    //
    // And a Mach receive, which is a sleep by another name: a thread waiting
    // on its own port for a message that will never come here. LibcBridge
    // answers it as a timeout, and a server loop goes round again on that --
    // so it has to take as long as the wait it asked for. Its idle there is
    // ended by any lock another thread lets go of, and with a busy main
    // thread that was no wait at all: a guest's receive thread made 2.3
    // million mach_msg calls a heartbeat. A receive with no timeout of its own
    // is held a quarter of a second at a time; one with MACH_RCV_TIMEOUT for
    // the milliseconds it gave, the sixth argument, second on the stack.
    //
    // And held for good when it asked for no timeout and sends nothing,
    // because that is the one answer a device gives it: such a receive does
    // not come back until a message does. Answered as a timeout every quarter
    // second instead, it came back with a status the caller had no reason to
    // expect -- Unity's Mono runs its Mach exception server as
    // `result = mach_msg(rcv); g_assert(result == MACH_MSG_SUCCESS);` and
    // aborted (mini-darwin.c:256) before the game drew anything.
    //
    // Which of these an import is, its name says, and classifyImports has
    // read it (import_waits_): asked here of the name, it was seven compares
    // on every trap that came this far -- a GL call's, a CoreGraphics call's.
    uint8_t waits = import_index < import_waits_.size()
                        ? __atomic_load_n(&import_waits_[import_index], __ATOMIC_RELAXED)
                        : kWaitsUnread;
    if (waits == kWaitsUnread) waits = waitsOfImport(sym);
    const bool mach_receive = waits == kWaitsMach && (cpu.r[1] & 0x2u);
    const bool mach_receive_forever = mach_receive && !(cpu.r[1] & 0x100u) && !(cpu.r[1] & 0x1u);
    // Unless there is a message, which there now can be: exception_raise for a
    // fault in a page the guest closed, queued by the thread that took it and
    // waiting on this receive. Then the wait is over and LibcBridge hands the
    // message across. The port is the fifth argument, first on the stack. One
    // load when nothing is queued anywhere; see MachExceptions::pending.
    const bool mach_message_waiting =
        mach_receive && libc_.machExceptions().pending(memory_.read<uint32_t>(cpu.sp()));
    if (mach_message_waiting && current_thread_) current_thread_->sleep_until = 0.0;
    // How long a sleep asks for, in seconds, in each of its five spellings.
    const bool sleep_call = waits == kWaitsSleep;
    auto sleep_asked = [&]() -> double {
        if (sym == "_usleep") return cpu.r[0] / 1e6;
        if (sym == "_sleep") return static_cast<double>(cpu.r[0]);
        if (sym == "_mach_wait_until") {
            // A deadline in the ticks mach_absolute_time answers, which are
            // the host's; see that bridge. Asked again on each re-entry, and
            // the first reading is the one sleep_until keeps.
            const uint64_t deadline = cpu.r[0] | (static_cast<uint64_t>(cpu.r[1]) << 32);
            const uint64_t ticks = mach_absolute_time();
            if (deadline <= ticks) return 0.0;
            mach_timebase_info_data_t tb{};
            mach_timebase_info(&tb);
            return static_cast<double>(deadline - ticks) * (tb.numer ? tb.numer : 1) /
                   (tb.denom ? tb.denom : 1) / 1e9;
        }
        if (sym == kSleepFor) {
            // A duration of nanoseconds, a long long, by reference.
            if (cpu.r[0] && memory_.regionEnd(cpu.r[0]) >= static_cast<uint64_t>(cpu.r[0]) + 8)
                return static_cast<int64_t>(memory_.read<uint64_t>(cpu.r[0])) / 1e9;
            return 0.0;
        }
        // struct timespec: two 32-bit longs.
        if (cpu.r[0])
            return memory_.read<uint32_t>(cpu.r[0]) + memory_.read<uint32_t>(cpu.r[0] + 4) / 1e9;
        return 0.0;
    };
    if (current_thread_ && !mach_message_waiting && (sleep_call || mach_receive)) {
        auto now = [] {
            struct timeval tv;
            gettimeofday(&tv, nullptr);
            return tv.tv_sec + tv.tv_usec / 1e6;
        };
        double want = 0.0;
        if (mach_receive) {
            constexpr uint32_t kMachRcvTimeout = 0x100;
            want = (cpu.r[1] & kMachRcvTimeout) ? memory_.read<uint32_t>(cpu.sp() + 4) / 1e3
                                                : 0.25;
        } else {
            want = sleep_asked();
        }
        constexpr double kShortSleep = 0.001;
        GuestThread* t = current_thread_;
        if (want < kShortSleep) {
            t->sleep_until = 0.0;
        } else {
            if (t->sleep_until == 0.0) t->sleep_until = now() + want;
            if (mach_receive_forever && now() >= t->sleep_until) t->sleep_until = now() + want;
            // A receive that waits for good is held whatever the clock says.
            // Asked of the clock, the re-arm above and this test are two
            // readings, and a thread descheduled for a quarter of a second
            // between them -- a loaded host, a collector stopping the world --
            // fell through to LibcBridge's timeout: a Mono guest's
            // exception server asserted SUCCESS (mini-darwin.c:256) seconds
            // into a run, and its collector then walked the dead
            // thread's stack off the end.
            if (mach_receive_forever || now() < t->sleep_until) {
                libc_.requestYield();
                if (interpreter.inCompiled()) {
                    ++spurious_wakes_;
                    interpreter.requestParkUnwind();
                }
                r.handled = true;
                return r;
            }
            // How far past its own deadline the thread got here, which is the
            // difference between the rate it asked for and the rate it will
            // actually run at. See GuestThread::slept_late.
            const double late = now() - t->sleep_until;
            t->slept_late += late;
            if (late > t->worst_late) t->worst_late = late;
            ++t->sleeps;
            t->sleep_until = 0.0;
        }
    }

    // ---- sleeping, on the main context
    //
    // Which was "back at once, and pump", because under the cooperative
    // scheduler that was the whole of the threads a main context that slept
    // left asleep. With a host thread to each of them it is waited out: see
    // waitOutMainSleep. Under a millisecond is still a yield, as it is for a
    // worker above and for the same reason -- a spinlock's backoff sleeps a
    // microsecond, and is entitled to mean "now". LibcBridge answers the call
    // either way; what is added here is the time.
    //
    // Not from inside the pump, where the main context is already running
    // something it was handed and a wait would hold everything behind it,
    // and not on a thread a framework lent a callback, which is not the main
    // context however it reads here.
    if (!current_thread_ && sleep_call && !pumping_ && !shut_down_ &&
        pthread_main_np() && mainSleeps()) {
        const double want = sleep_asked();
        if (want >= 0.001) waitOutMainSleep(interpreter, want);
    }

    // The five remaining bridges, tried in turn -- but only the first time an
    // import is seen. Each of them answers by comparing the symbol against its
    // own list, so an unrouted call to pthread_mutex_lock walks the whole of
    // OpenGL, OpenAL, CoreGraphics and CoreAudio before reaching libSystem, and
    // then most of libSystem. Which bridge owns a symbol never changes, so it
    // is worth remembering.
    //
    // Asked here, ahead of this function's own chain, rather than after it: a
    // symbol with a route recorded is one that fell through every question
    // below on the call that recorded it, so asking them again can only ever
    // produce the same eighty no's. The chain is short next to the bridges'
    // own, but a routed import pays it on every single trap.
    if (route_.size() <= import_index) {
        route_.resize(loader_.imports().size(), Route::Unknown);
    }
    // Which traps are hot, by name. IOS32_SYMHIST=N reports the top N at the
    // end of a run.
    //
    // Worth carrying because the question it answers cannot be answered by
    // reading: the bridge lock serialises every trap, so what decides whether
    // guest threads can run in parallel is the *dynamic* share of traps that
    // touch no bridge state -- and a count of how many such symbols exist
    // predicts nothing. 89 of libc's 495 shims are pure computation, which
    // moves nothing at all if the hot traps are malloc and objc_msgSend.
    // One counter on a path that already does a vector index.
    //
    // Bounded by the histogram's own length, which is the most the import
    // table can come to: the table grows after the image is classified --
    // Loader::trapForSymbol appends a trap for every name the guest looks up
    // at run time -- dlsym, a guest signal handler's return, the framework
    // calls a loaded bundle makes -- up to the room the loader reserved, and
    // the array is made that long (classifyImports), since the interpreters
    // hold a pointer to its storage and it cannot grow. It was once as long
    // as the table stood at the load, and counted unbounded: every trap on a
    // later import added one to the eight bytes its index named past the
    // array's end, which were the heap's. Counting is on
    // whenever the stall watch has found the main thread stuck, so it
    // happened to Unity games that stall at a level load: the
    // end-of-walk fault read a witness table pointer in Swift's metadata cache
    // one byte late, or followed a node pointer in the guest's reference ledger
    // one byte late, and Guard Malloc stopped this line
    // writing past the end. Then bounded, the later imports went uncounted,
    // and an app that binds its own imports through dlsym took five million
    // traps a heartbeat that said three.
    if (counting_traps_.load(std::memory_order_relaxed) && import_index < sym_hits_.size())
        sym_hits_[import_index].fetch_add(1, std::memory_order_relaxed);
    // The guest's own mutual exclusion, which for some guests is most of
    // what reaches this far. One compare against the word Sym took on arrival
    // stands in front of the whole family; see Sym::pthreadPrefix and
    // dispatchGuestMutex. The block used to be eight hundred lines further
    // down the chain, and mutex_fast_ puts it back there.
    if (mutex_fast_ && __builtin_expect(sym.pthreadPrefix(), 0)) {
        if (dispatchGuestMutex(interpreter, sym, r)) return r;
    }
    // And the spin locks, on the same path and by the same door. Not behind
    // mutex_fast_: that switch exists to price the *move* of the pthread block
    // to the head of this chain, and these were never anywhere else to be
    // moved from. See Sym::spinPrefix.
    if (__builtin_expect(sym.spinPrefix(), 0)) {
        if (dispatchGuestMutex(interpreter, sym, r)) return r;
    }
    // A hand-written creation asked for with kCFAllocatorNull, which on a
    // device has no memory to make anything in and answers NULL. Asked here,
    // in front of every bridge, because the bridges step over the allocator
    // unread; the generated ones answer for themselves. The name is asked
    // once per import and the word only of an import that is one of these.
    if (makes_with_allocator_.size() <= import_index) {
        makes_with_allocator_.resize(loader_.imports().size(), 0);
    }
    if (import_index < makes_with_allocator_.size()) {
        uint8_t& makes = makes_with_allocator_[import_index];
        if (!makes) makes = makesWithAllocator(sym.c_str()) ? 2 : 1;
        if (makes == 2 && isNullAllocator(cpu.r[0])) {
            noteNullAllocator(sym.c_str());
            cpu.r[0] = 0;
            cpu.pc() = cpu.lr() & ~1u;
            r.handled = true;
            return r;
        }
    }
    const Route route = route_[import_index];
    uint32_t lr = cpu.lr();
    std::string err;

    auto tryBridge = [&](Route which) -> int {
        bool ok = false;
        switch (which) {
            case Route::Gles:
                ok = gles_.call(sym, interpreter, memory_, libc_.heap(), &err,
                                glesEntry(import_index));
                break;
            case Route::Al: ok = al_.call(sym, interpreter, memory_, &err); break;
            case Route::Cg: ok = cg_.call(sym, interpreter, memory_, *this, &err); break;
            case Route::Audio:
                ok = audio_.call(sym, interpreter, memory_, *this, libc_.heap(), &err);
                break;
            case Route::Libc:
                ok = libc_.call(sym, interpreter, *this, &err,
                                libcEntry(import_index));
                break;
            case Route::Gen: {
                gen::Handler h =
                    import_index < gen_handler_.size() ? gen_handler_[import_index] : nullptr;
                if (!h) return 0;
                gen::Frame f(interpreter, memory_, *this);
                f.named(sym.c_str());
                h(f);
                ok = true;
                break;
            }
            default: return 0;
        }
        if (ok) {
            cpu.pc() = lr & ~1u;
            // A longjmp answers somewhere other than its caller, and the
            // captured lr above is the one thing that cannot say so.
            if (which == Route::Libc) {
                if (uint32_t at = libc_.takeResume()) cpu.pc() = at;
            }
            // Sleeping is where a guest thread gets its turn. Without this the
            // only pump point is between frames, and any initialiser that waits
            // for its own worker to answer deadlocks -- which is exactly what
            // CRI's audio init does. Inside a pump the flag belongs to the
            // thread that set it, so it is left alone.
            if (which == Route::Libc && !pumping_ && libc_.takeYield()) pumpThreads();
            route_[import_index] = which;
            r.handled = true;
            return 1;
        }
        return err.empty() ? 0 : -1;
    };

    if (route != Route::Unknown) {
        int got = tryBridge(route);
        if (got == 1) return r;
        if (got == -1) { r.error = err; return r; }
        // A remembered route that now declines means the symbol was never
        // really its own; fall through and look again rather than fail.
    }
    // ---- and from here down, one case per group of arms
    //
    // The same shape as LibcBridge::call's switch and for the same reason: the
    // hundred and fifty questions below used to be asked in order on every
    // trap that reached them, so what an ObjC-runtime or GCD trap cost was its
    // position. ARC's retain/release pair and the autorelease pool are at the
    // bottom of the chain, and they are what a guest of this era traps for
    // most after objc_msgSend itself. --bench-import on a guest, min of
    // five, IOS32_SECTIONS=0 against the default:
    //
    //   _dispatch_once                  case  74  211 ns -> 66
    //   _CFAbsoluteTimeGetCurrent       case 104  288 ns -> 40
    //   _NSGetUncaughtExceptionHandler  case 118  312 ns -> 34
    //   _objc_autoreleasePoolPush       case 135  423 ns -> 84
    //
    // Over the 126 symbols that guest imports that this chain spells out,
    // the arms walked fall from a mean of 91 to 2.0.
    //
    // Cut at every point where no local declaration's live range crosses, and
    // the cases fall through, so entering at case 0 is the chain exactly as it
    // was. `entry` comes from objc_entry_, worked out once per import at load.
    // See dispatchSection for how a name's case is derived and why 0 -- the
    // whole chain -- is what an unrecognised name gets.
    //
    // What is *above* this switch stays above it and runs on every trap: the
    // pump's cadence, the unlocked and mutex fast paths, the section, the
    // sleep-on-a-worker answer and the route lookup. Only the arms move.
    const uint16_t entry = objcEntry(import_index);
    switch (entry) {

    // The sends a modern compiler writes as calls.
    //
    // `[NSString alloc]` has not been an objc_msgSend since the runtime grew
    // objc_alloc: clang emits the direct call and libobjc takes a shortcut
    // through it. There is no shortcut to take here, and no need for one --
    // what each of these means is one ordinary send, so each is turned back
    // into the send it stands for and handed to the one path that knows about
    // guest classes, shells, handles and guest IMPs. Answering them
    // separately would be a second implementation of that path.
    //
    // A tweak is where this shows: the app is from 2013 and its compiler had
    // none of these, but a dylib somebody builds today to inject into it has
    // all of them, and stops on the first.
    case 0: {
