// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: Mach and POSIX semaphores, pthread condition variables, and the sorts that call back.
    // IOS32_MUTEX_FAST=0's other half: the block answered from exactly where
    // it used to be, a hundred and eighty-four `sym == "..."` comparisons and
    // seven `sym.compare`s into the chain. One bool on a path that has
    // already asked all of those, and the only way to price the move from
    // inside the same binary. See mutex_fast_.
    case 75: {
    if (!mutex_fast_ && dispatchGuestMutex(interpreter, sym, r)) return r;
    }  // and on into case 76
    // ---- Mach semaphores
    //
    // Handled here rather than with the rest of libc because a wait that finds
    // nothing to take has to park the thread on its trap, and only this side
    // knows which thread is running. Answering the wait instead -- with an
    // interrupted-wait status, which every caller retries -- looks the same
    // from the guest and is not: the retry is a tight loop, and a thread
    // spinning in one spends its whole slice there without letting whoever
    // would post the semaphore reach the point of posting it. That is a
    // livelock, and it is what Unity's job system does on its worker threads.
    case 76: {
    constexpr uint32_t kKernSuccess = 0, kKernInvalidArgument = 4,
                       kKernAborted = 14, kKernTimedOut = 49;
    // IOS32_SEMWATCH=1 prints every one of these with the context that made it.
    // The summaries say what the semaphores hold now and how many posts each
    // has ever had; what they cannot say is the *order* -- which thread waited
    // before which posted, and therefore which side of a handshake is the one
    // that never arrived. A deadlock between four threads is a sequence, and a
    // snapshot of a sequence is not one.
    static const bool semwatch = getenv("IOS32_SEMWATCH") != nullptr;
    auto semlog = [&](const char* what, uint32_t port, int32_t extra) {
        if (!semwatch) return;
        NSLog(@"ios32: sem %s %u count %d ctx %#x from %#x%s", what, port,
              libc_.semaphoreKnown(port) ? libc_.semaphoreValue(port) : -1,
              contextId(), cpu.lr() & ~1u,
              extra ? " (parked)" : "");
    };
    if (sym == "_semaphore_create") {
        uint32_t out = cpu.r[1];
        uint32_t port = libc_.semaphoreCreate(static_cast<int32_t>(cpu.r[3]));
        if (out && memory_.regionEnd(out) >= out + 4) memory_.write<uint32_t>(out, port);
        semlog("create", port, 0);
        returnToGuest(interpreter, kKernSuccess);
        r.handled = true;
        return r;
    }
    if (sym == "_semaphore_destroy") {
        semlog("destroy", cpu.r[1], 0);
        libc_.semaphoreDestroy(cpu.r[1]);
        returnToGuest(interpreter, kKernSuccess);
        r.handled = true;
        return r;
    }
    if (sym == "_semaphore_signal" || sym == "_semaphore_signal_all") {
        const uint32_t port = cpu.r[0];
        if (!libc_.semaphoreKnown(port)) {
            // Said, because it is the one shape of lost post that leaves no
            // trace: the waiter is parked on a port that exists and this
            // caller is posting to one that does not, so both summaries look
            // like "nobody ever posted" and neither says a post was made and
            // thrown away. Bounded, and with where it came from.
            static uint32_t unknown = 0;
            if (++unknown <= 12) {
                NSLog(@"ios32: the guest posted semaphore %#x, which was never "
                      @"created here (from %#x)", port, cpu.lr() & ~1u);
            }
            returnToGuest(interpreter, kKernInvalidArgument);
        } else {
            noteGuestWakes(port);
            libc_.semaphorePost(port);
            guestSemaphorePosted();
            semlog("post", port, 0);
            returnToGuest(interpreter, kKernSuccess);
        }
        r.handled = true;
        return r;
    }
    if (sym == "_semaphore_wait" || sym == "_semaphore_timedwait") {
        const uint32_t port = cpu.r[0];
        if (!libc_.semaphoreKnown(port)) {
            // Named, the way a post to a port that does not exist is. A wait
            // on one is the same lost handshake read from the other end, and
            // what the guest makes of the refusal is its own business:
            // Mono prints "Failed to wait on a semaphore
            // (errno:14)", which is a stale errno rather than a diagnosis --
            // this line is the diagnosis.
            static uint32_t unknown = 0;
            if (++unknown <= 12) {
                NSLog(@"ios32: the guest waited on semaphore %#x, which was "
                      @"never created here (from %#x)", port, cpu.lr() & ~1u);
            }
            returnToGuest(interpreter, kKernInvalidArgument);
            r.handled = true;
            return r;
        }
        if (libc_.semaphoreTake(port)) {
            if (current_thread_) {
                current_thread_->wait_sem = 0;
                current_thread_->wait_deadline = 0.0;
            }
            semlog("took", port, 0);
            returnToGuest(interpreter, kKernSuccess);
            r.handled = true;
            return r;
        }
        // A mach_timespec_t goes by value, so the two words of it follow the
        // port in the registers rather than behind a pointer.
        auto now = [] {
            struct timeval tv;
            gettimeofday(&tv, nullptr);
            return tv.tv_sec + tv.tv_usec / 1e6;
        };
        if (GuestThread* t = current_thread_) {
            if (t->wait_sem != port) {
                t->wait_sem = port;
                t->wait_deadline = sym == "_semaphore_timedwait"
                                       ? now() + cpu.r[1] + cpu.r[2] / 1e9
                                       : 0.0;
            }
            if (t->wait_deadline != 0.0 && now() >= t->wait_deadline) {
                t->wait_sem = 0;
                t->wait_deadline = 0.0;
                returnToGuest(interpreter, kKernTimedOut);
            } else {
                // Left on the trap, so the wait is all this thread does with
                // every slice it is given until the count moves. That reads as
                // a spin for a thread with a host thread of its own -- it is
                // not given slices, it runs -- and it is not one: requestYield
                // breaks hostedThreadMain's inner loop and parkHostedThread
                // waits on a condition variable for kParkSlice. Measured, on a
                // guest whose job system leaves two workers here: their step
                // counts do not move between heartbeats at all.
                //
                // A second wait on top of that was written and taken out
                // again. It cost fifty milliseconds where the park costs two,
                // and changed no step count in either direction.
                //
                // What the park listens for is a post to this port, counted
                // from here: inside the section, after the test above.
                t->park_sem = port;
                t->park_sem_posts = libc_.semaphorePostsNear(port);
                libc_.requestYield();
                if (interpreter.inCompiled()) {
                    ++spurious_wakes_;
                    interpreter.requestParkUnwind();
                }
            }
            r.handled = true;
            return r;
        }
        // On the main context there is nothing to park: stopping it stops the
        // frame. So the thread that would post it is run instead -- bounded,
        // exactly as the POSIX twin below and the mutex takeover above are,
        // because nothing guarantees such a thread exists.
        //
        // That spin is the whole of this fix, and the reason it is here is
        // that the twins were separate. sem_wait grew it first; this one
        // went on answering "interrupted" alone -- which is the one status a
        // caller is *obliged* to retry, and which FMOD does not: its
        // FMOD_OS_Semaphore_Wait turns every non-zero return from
        // semaphore_wait into FMOD_ERR_INTERNAL whatever the status says.
        // Thread::init waits here for the mixer thread it has just created to
        // post its startup semaphore, so a single KERN_ABORTED cost
        // a guest the entire of its audio: "FMOD failed to initialize
        // ... An error occured that wasn't supposed to", both of that thread's
        // semaphores destroyed a millisecond after they were made, and the app
        // ran on with a render callback installed on an output unit nobody
        // ever started. The post arrives about a millisecond after the thread
        // does, so this ends on one of its first passes.
        //
        // Bounded by the clock rather than by a pass count, which is what
        // sem_wait uses: this is also what Mono's main thread waits on, and a
        // wait nobody is going to post must not spend more than a frame or two
        // here before falling through to the interrupted answer below -- which
        // is still exactly what it then gets. A timed wait is bounded by its
        // own timeout as well, because answering it later than it asked would
        // be a worse lie than answering it early.
        //
        // Yielded rather than spun, which is the difference between this and
        // the bare loop that sem_wait uses. handOverGuestTurn only lets go
        // when somebody has already asked for the turn, and the thread that is
        // about to post has not asked yet -- it was created microseconds ago
        // and is still on its way to its first bridge call. So a spin of that
        // shape declines four thousand times in under a millisecond and gives
        // up a hair before the post arrives, which is exactly what it did
        // measured here. yieldGuestTurn actually releases the section and
        // sleeps, so the poster can take it.
        if (anyGuestWorkPending()) {
            constexpr double kMainSemSeconds = 0.05;
            double budget = kMainSemSeconds;
            if (sym == "_semaphore_timedwait") {
                const double asked = cpu.r[1] + cpu.r[2] / 1e9;
                if (asked < budget) budget = asked;
            }
            const double give_up = now() + budget;
            // Asked, then slept, then asked again -- and never slept and then
            // left. The loop this replaces tested the clock after the sleep,
            // so a post that arrived during the last millisecond of the budget
            // was one nobody ever took: the wait had already gone.
            //
            // That is not a corner. A guest's FMOD gave up on a Mach semaphore
            // after its fifty milliseconds and the mixer thread's post
            // landed **one millisecond later**, on a port FMOD had destroyed
            // by then -- "the guest posted semaphore 0xf, which was never
            // created here", and the app ran on with no audio at all. Which
            // side of the sleep the last question falls on is the whole
            // difference between that and a working handshake, and it is also
            // why IOS32_SEMWATCH=1 "fixed" it: the extra line moved the
            // timing. See ios32-mach-semaphore-twins; the POSIX twin below
            // already ends its loop on the take.
            for (;;) {
                libc_.requestYield();
                if (!pumping_) pumpThreads();
                if (libc_.semaphoreTake(port)) {
                    semlog("took", port, 0);
                    returnToGuest(interpreter, kKernSuccess);
                    r.handled = true;
                    return r;
                }
                if (now() >= give_up) break;
                // A millisecond at a time: dropGuestTurnFor returns as soon as
                // nobody wants the turn any more, so a poster that is ready
                // costs one pass and a queue with nothing in it costs the
                // sleep rather than a core.
                yieldGuestTurn(0.001);
            }
            if (++main_sem_waits_ <= 8) {
                NSLog(@"ios32: main context gave up waiting on Mach semaphore "
                      @"%u after %.0f ms (from %#x)", port, budget * 1000,
                      cpu.lr() & ~1u);
            }
        }
        libc_.requestYield();
        returnToGuest(interpreter, sym == "_semaphore_wait" ? kKernAborted : kKernTimedOut);
        // And to a framework's thread, which no yield of ours reaches; see
        // handOverGuestTurn.
        handOverGuestTurn();
        // The same retry-forever spin the condition wait answers with, and the
        // same cost when the count is another host thread's to move; see
        // yieldGuestTurn. Counted on the port, which stands in for the
        // condition here.
        if (port != main_wait_cond_) {
            main_wait_cond_ = port;
            main_wait_spins_ = 0;
        } else if (++main_wait_spins_ > kMainWaitSpins && !anyGuestWorkPending()) {
            yieldGuestTurn(kMainWaitYield);
        }
        r.handled = true;
        return r;
    }

    // ---- POSIX named semaphores
    //
    // The same counts and the same parking as the Mach pair above, and here
    // for the same reason. This is how FMOD starts its mixer thread, so an
    // unbridged sem_open is not a missing detail: Thread::initThread gives up
    // when its semaphore cannot be created, OutputCoreAudio::start returns
    // before AudioSessionSetActive and AudioOutputUnitStart, and the game runs
    // with a render callback installed on an output unit nobody ever started.
    constexpr uint32_t kSemFail = 0xFFFFFFFFu;  // -1
    if (sym == "_sem_open") {
        // (name, oflag, mode, value); variadic, but all four are words and go
        // in registers. SEM_FAILED is a real answer here and has to be:
        // FMOD_OS_Semaphore_Create tests for it and loops back to re-read the
        // clock its name comes from, so refusing an O_EXCL create over a name
        // that is taken is what makes it pick a different one. Refusing for
        // any other reason would be the infinite loop -- the retry only ever
        // changes the name.
        const std::string want = guestString(cpu.r[0]);
        const int32_t oflag = static_cast<int32_t>(cpu.r[1]);
        uint32_t port = libc_.semaphoreOpen(want, oflag,
                                            static_cast<int32_t>(cpu.r[3]));
        // A name that is taken, being created again, with nobody parked on
        // what it names.
        //
        // The comment above says a refusal is what makes the caller pick a
        // different name. Measured, this FMOD does not: a guest's asks for
        // one "org.fmod.sem-" name hundreds of times in a row and never varies
        // it -- the hexadecimal is the address of the object that owns the
        // semaphore, so the name only changes when the allocator hands out a
        // different address. Its first semaphore was made, its owner freed,
        // the address handed out again, and the second create then collided
        // with a name whose semaphore nothing could reach: FMOD calls neither
        // sem_unlink nor sem_close, ever, so nothing was going to give it
        // back. Unity's audio thread waited on the handshake that never came,
        // the main thread waited on the mutex that thread holds, and the guest
        // sat on its splash printing "PlayerLoop called recursively!".
        //
        // So a create over a name no thread is parked on takes the name. The
        // old counter is left alone rather than destroyed -- whoever still
        // holds that port goes on using it, which is what sem_unlink does --
        // and a name somebody *is* waiting on is still refused, because that
        // one has a live user and handing it over would strand them.
        if (!port && (oflag & O_CREAT) && (oflag & O_EXCL)) {
            const uint32_t old = libc_.semaphoreNamed(want);
            bool waited_on = false;
            for (const GuestThread& t : threads_) {
                if (t.wait_sem == old) { waited_on = true; break; }
            }
            if (old && !waited_on) {
                libc_.semaphoreUnlink(want);
                port = libc_.semaphoreOpen(want, oflag,
                                           static_cast<int32_t>(cpu.r[3]));
                static uint32_t retaken = 0;
                if (port && ++retaken <= 8) {
                    NSLog(@"ios32: sem_open took \"%s\" back: it was left "
                          @"named by a semaphore nobody is waiting on",
                          want.c_str());
                }
            }
        }
        if (!port) {
            // Named, on a budget. The count alone says a guest is looping and
            // not what it is looping over, and the name is the whole of the
            // question: one name refused three thousand times is a guest that
            // cannot get past a semaphore it already made, and three thousand
            // different names is one working through a space.
            if (++sem_open_refusals_ <= 8) {
                NSLog(@"ios32: sem_open refused \"%s\": that name is taken "
                      @"and something is waiting on it", want.c_str());
            }
            libc_.setErrno(memory_, (cpu.r[1] & O_CREAT) ? EEXIST : ENOENT);
            returnToGuest(interpreter, kSemFail);
            r.handled = true;
            return r;
        }
        returnToGuest(interpreter, port);
        r.handled = true;
        return r;
    }
    if (sym == "_sem_post") {
        const uint32_t port = cpu.r[0];
        const bool known = libc_.semaphoreKnown(port);
        if (known) {
            noteGuestWakes(port);
            libc_.semaphorePost(port);
            guestSemaphorePosted();
        }
        returnToGuest(interpreter, known ? 0 : kSemFail);
        r.handled = true;
        return r;
    }
    if (sym == "_sem_close") {
        // A descriptor and nothing else. Neither this nor sem_unlink ends the
        // count: unlink takes the name away and the semaphore goes on working
        // for whoever holds it, which is what POSIX says and what the
        // open-then-unlink idiom depends on. There is one descriptor per port
        // here, so there is nothing to give up.
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    if (sym == "_sem_unlink") {
        libc_.semaphoreUnlink(guestString(cpu.r[0]));
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    if (sym == "_sem_wait" || sym == "_sem_trywait") {
        const uint32_t port = cpu.r[0];
        if (!libc_.semaphoreKnown(port)) {
            returnToGuest(interpreter, kSemFail);
            r.handled = true;
            return r;
        }
        if (libc_.semaphoreTake(port)) {
            if (current_thread_) {
                current_thread_->wait_sem = 0;
                current_thread_->wait_deadline = 0.0;
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_sem_trywait") {
            returnToGuest(interpreter, kSemFail);
            r.handled = true;
            return r;
        }
        if (GuestThread* t = current_thread_) {
            if (t->wait_sem != port) semlog("wait", port, 1);
            // Left on the trap, as the Mach wait is: the wait is all this
            // thread does with every slice until the count moves.
            t->wait_sem = port;
            t->wait_deadline = 0.0;
            t->park_sem = port;
            t->park_sem_posts = libc_.semaphorePostsNear(port);
            libc_.requestYield();
            if (interpreter.inCompiled()) {
                ++spurious_wakes_;
                interpreter.requestParkUnwind();
            }
            r.handled = true;
            return r;
        }
        // The main context cannot park, and unlike the Mach wait there is no
        // answer here meaning "interrupted, try again": FMOD_OS_Semaphore_Wait
        // turns every negative return into a hard error rather than a retry.
        // So the thread that would post it is run instead -- bounded, as the
        // mutex takeover above is, because nothing guarantees one exists.
        bool got = false;
        for (int spin = 0; spin < 4096 && !got; ++spin) {
            libc_.requestYield();
            if (!pumping_) pumpThreads();
            // A framework's thread can be the one that posts it; see
            // handOverGuestTurn.
            handOverGuestTurn();
            got = libc_.semaphoreTake(port);
        }
        if (!got && ++main_sem_waits_ <= 8)
            NSLog(@"ios32: main context gave up waiting on semaphore %u", port);
        returnToGuest(interpreter, got ? 0 : kSemFail);
        r.handled = true;
        return r;
    }
    }  // and on into case 77

    case 77: {
    if (sym == "_pthread_cond_wait" || sym == "_pthread_cond_timedwait" ||
        sym == "_pthread_cond_timedwait_relative_np") {
        uint32_t cond = cpu.r[0];
        // The relative form is the same wait with the deadline expressed the
        // other way: a duration from now rather than a moment. Named rather
        // than measured -- the length of the symbol used to decide this, and a
        // third name is longer than both.
        const bool relative = sym == "_pthread_cond_timedwait_relative_np";
        const bool timed = relative || sym == "_pthread_cond_timedwait";
        // A timed wait has to be able to time out. CRI's servers use one as
        // their tick: the file-access server waits with a deadline, runs the
        // work that has been queued to it, and waits again. Treating the timed
        // form as a plain wait means it only ever runs when something happens
        // to signal it, which for the read queue is never -- the movie file was
        // opened and then two reads were issued in two minutes while the main
        // thread spun waiting for the data.
        //
        // The deadline is an absolute guest timespec: two 32-bit longs.
        double deadline = 0.0;
        if (timed && cpu.r[2]) {
            uint32_t sec = memory_.read<uint32_t>(cpu.r[2]);
            uint32_t nsec = memory_.read<uint32_t>(cpu.r[2] + 4);
            deadline = static_cast<double>(sec) + nsec / 1e9;
            if (relative) {
                struct timeval tv;
                gettimeofday(&tv, nullptr);
                deadline += tv.tv_sec + tv.tv_usec / 1e6;
            }
        }
        auto expired = [&] {
            if (!timed || deadline == 0.0) return false;
            struct timeval tv;
            gettimeofday(&tv, nullptr);
            return (tv.tv_sec + tv.tv_usec / 1e6) >= deadline;
        };
        constexpr uint32_t kETimedOut = 60;
        if (current_thread_) {
            // A guest thread can really block: leaving pc on the trap means the
            // wait is re-entered at the start of every later slice, and the
            // thread makes no progress until the signal count moves. That is
            // what lets an initialiser hold its worker back until it is ready.
            GuestThread& t = *current_thread_;
            // A wait re-entered keeps the deadline it began with. The relative
            // form reads "this long from now", and read again at every entry
            // it never came due: a guest's worker that waits a few
            // milliseconds at a time had its park ended at once on the deadline
            // the first entry wrote down, and it went round its trap 2.5
            // million times a second for the whole of the level load.
            if (timed && t.wait_cond == cond && t.wait_deadline > 0.0)
                deadline = t.wait_deadline;
            const bool woken =
                t.wait_cond == cond && libc_.condGeneration(cond) > t.wait_gen;
            // Waking means walking out holding the mutex again. If someone
            // else has it, the thread stays parked on the trap and retries;
            // the generation stays ahead of wait_gen, so the wake is not
            // lost, only deferred until the mutex is free.
            //
            // Through the table's own lock, like every other move of
            // ownership: the mutex a wait released is a mutex another host
            // thread may be blocked on this instant, and the depth restored
            // here is the depth the *guest* had, which is why this is not
            // simply takeGuestMutex.
            auto reacquire = [&]() -> bool {
                if (!t.wait_mutex) return true;
                // The swap the uncontended path makes, and then the depth the
                // *guest* had put back over the 1 that swap wrote -- which is
                // why this is not simply takeGuestMutex. Safe to overwrite
                // because nobody but the owner touches the depth and this
                // context is now the owner.
                GuestMutex& m = *guestMutexMake(t.wait_mutex);
                if (!takeGuestMutexSlot(m, contextId())) return false;
                m.depth.store(t.wait_mutex_depth, std::memory_order_relaxed);
                t.wait_mutex = 0;
                t.wait_mutex_depth = 0;
                return true;
            };
            // A signal that came while this trap waited to be let into the
            // bridge. The wait below is registered at the generation the cond
            // has *now*, and a guest thread's park has no spurious wakeups, so
            // a broadcast in that gap was slept through for good: a runtime
            // that passes one baton between its threads by setting a word and
            // broadcasting the next thread's cond, and checks the word with no
            // lock held, had all three of its contexts waiting on a baton the
            // sleeper itself held. A pthread registers itself on the cond the
            // moment it calls. So a wait that would begin now, after any
            // signal since its trap arrived, returns at once as a spurious
            // wakeup instead -- the mutex never let go of -- and the caller's
            // own loop looks at its predicate again.
            if (t.wait_cond != cond && libc_.condSignals() != t.trap_signals) {
                ++spurious_wakes_;
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            if ((woken || expired()) && reacquire()) {
                t.wait_cond = 0;
                t.wait_reacquiring = false;
                t.wait_deadline = 0.0;
                t.locks_held.store(t.locks_saved, std::memory_order_relaxed);
                t.locks_saved = 0;
                returnToGuest(interpreter, woken ? 0 : kETimedOut);
            } else {
                if (t.wait_cond != cond) {
                    t.wait_cond = cond;
                    // Kept after the wait is over: the condition a worker
                    // goes back to sleep on is the one it last slept on, and
                    // that is what a signal sent while it is on its way
                    // there is waited on. See rtSettleCond.
                    t.last_cond = cond;
                    t.wait_gen = libc_.condGeneration(cond);
                    t.wait_deadline = timed ? deadline : 0.0;
                    // A wait releases the mutex it was handed, which is the
                    // whole point of the pattern. Without this the thread
                    // would still count as inside a critical section and the
                    // pump would keep handing it slices it cannot use.
                    t.locks_saved =
                        t.locks_held.exchange(0, std::memory_order_relaxed);
                    // And the ownership goes with it, so the signaller can
                    // take the mutex the protocol says the wait released.
                    const uint32_t mtx = cpu.r[1];
                    if (mtx) {
                        bool released = false;
                        GuestMutex* m = guestMutexLookUp(mtx);
                        if (m && m->owner.load(std::memory_order_relaxed) ==
                                     contextId()) {
                            t.wait_mutex = mtx;
                            t.wait_mutex_depth =
                                m->depth.load(std::memory_order_relaxed);
                            m->depth.store(0, std::memory_order_relaxed);
                            // Compare-and-swap for the reason dropGuestMutex
                            // gives: a takeover between the read above and
                            // here must not be undone by this.
                            uint32_t mine = contextId();
                            released = m->owner.compare_exchange_strong(
                                mine, 0, std::memory_order_seq_cst,
                                std::memory_order_relaxed);
                            if (!released) {
                                t.wait_mutex = 0;
                                t.wait_mutex_depth = 0;
                            }
                        }
                        // A release nobody is told about is a waiter that
                        // sleeps through it. The whole point of the pattern is
                        // that the thread which will do the signalling can now
                        // take this mutex.
                        if (released) guestMutexFreed();
                    }
                }
                // Woken, or out of time, and parked only for want of the
                // mutex: from here a release is what it waits for.
                //
                // Which is a wake taken, to a context standing aside for
                // this thread since it signalled: the usual caller signals
                // with the mutex held, and what it stands for is the thread
                // getting as far as it can, which is here. See rtWait.
                if (!t.wait_reacquiring && (woken || expired())) {
                    t.rt_wakes.fetch_add(1, std::memory_order_seq_cst);
                    rtNoteEvent();
                }
                t.wait_reacquiring = woken || expired();
                // What the park listens to: this condition's signals, and
                // those of the few that share its cell, not everybody's.
                t.wait_signals = libc_.condSignalsNear(cond);
                libc_.requestYield();
                // From inside compiled frames the park needs the C stack out
                // of the way first. See Interpreter::requestParkUnwind: guest
                // state is already exactly right, the host stack is the only
                // thing standing between this thread and its trap.
                if (interpreter.inCompiled()) {
                    ++spurious_wakes_;
                    interpreter.requestParkUnwind();
                }
            }
            r.handled = true;
            return r;
        }
        // On the main context blocking would stop the frame and there would be
        // nothing left to run. Yield -- which gives the threads their turn --
        // and report a spurious wakeup, which every correct caller re-tests.
        //
        // But the mutex the wait was handed has to come *off* this context
        // first, and go back on before the return. That half was free while a
        // guest mutex was a no-op and is not free now: a caller sits in
        // `lock(m); while (!ready) cond_wait(c, m); unlock(m);` and the thing
        // that will set `ready` needs m. Keeping m across the spurious wakeup
        // means the main context asks the question at thirty million steps a
        // second while the only context that can answer it is parked on the
        // lock. Measured on a guest: with the mutexes real and this missing,
        // it never leaves its loading screen -- 1.8 billion bridge calls, all
        // of them this wait -- and with them a no-op it reaches its menu. That is the loader wedge in its second shape,
        // and it is the same shape: the main context inside a guest critical
        // section while it polls something only a guest thread can move.
        //
        // Released and retaken rather than parked, because the main context
        // still cannot block -- see the mutex block above for why. The retake
        // is the same pump-and-retry, and it is nearly always uncontended: the
        // section was this context's a moment ago.
        const uint32_t held_mtx = cpu.r[1];
        // The signal count as the wait began, before anything is handed over:
        // a signal that lands during the first handover is the one waited for.
        const uint64_t gen_at_wait = libc_.condGeneration(cond);
        uint32_t held_depth = 0;
        if (held_mtx) {
            GuestMutex* m = guestMutexLookUp(held_mtx);
            if (m && m->owner.load(std::memory_order_relaxed) == contextId()) {
                held_depth = m->depth.load(std::memory_order_relaxed);
                m->depth.store(0, std::memory_order_relaxed);
                // See dropGuestMutex: the swap is what keeps a takeover from
                // being undone here.
                uint32_t mine = contextId();
                if (!m->owner.compare_exchange_strong(
                        mine, 0, std::memory_order_seq_cst,
                        std::memory_order_relaxed)) {
                    held_depth = 0;
                }
            }
            if (held_depth) {
                dropHeldCount(main_locks_);
                guestMutexFreed();
            }
        }
        libc_.requestYield();
        if (!pumping_ && libc_.takeYield()) pumpThreads();
        // The threads this context can run are not the only ones that signal:
        // see handOverGuestTurn.
        handOverGuestTurn();
        // And then on until the signal comes, as the wait would on a phone,
        // rather than back after that one round as a spurious wakeup.
        //
        // A spurious wakeup is allowed, and a caller that re-tests its
        // predicate loses nothing by one. Not every caller has a predicate.
        // A guest can run its simulation on a worker in lock step with
        // the frame: the frame signals the worker to take the steps the time
        // owes it and waits on a second condition until the worker signals
        // back, with no loop round the wait, and then draws. Back after one
        // round, the frame drew while the worker was half way through a step
        // -- the draw loop walked a std::vector the step was reallocating,
        // read its end out of a block that had been freed and reused, and
        // never met it: it drew without end, and then faulted.
        //
        // Still bounded, because the main context must not be lost to a
        // signal nobody sends: a phone would hang there, which helps no one.
        // A timed wait keeps its own deadline as well.
        if (libc_.condGeneration(cond) == gen_at_wait && !expired()) {
            const double began = CFAbsoluteTimeGetCurrent();
            const double give_up = began + kMainCondWaitSeconds;
            while (libc_.condGeneration(cond) == gen_at_wait && !expired() &&
                   CFAbsoluteTimeGetCurrent() < give_up) {
                // A worker's UI send first, as pumpDuringGuestWait takes it
                // first: the signal this waits for may be the very next thing
                // that worker does, and the send can only be made here. The
                // main queue is not drained until this thread is back in its
                // run loop, so without this the worker waited out
                // kMainHopGiveUp -- ten seconds, per send -- while the main
                // context sat in this loop waiting for the worker.
                //
                // Safe where it stands: the mutex the wait was handed is
                // already off this context, the turn is this context's (it is
                // lent further down, not here), and the list is swapped out
                // before any of it runs, so a send whose callback comes back
                // to a wait of its own finds the list empty rather than
                // itself. What a send runs in the guest is a nested call like
                // the ones pumpThreads' queued blocks already make from this
                // line.
                if (!current_thread_ && !shut_down_) runPendingMainHops();
                // A stop asked for this context while it waits here. It parks
                // only at a trap's arrival otherwise (see dispatch), and a
                // main context inside this loop reaches none: a collector on
                // a worker asked, waited out its two seconds, withdrew the
                // stop, and stopped the world again at its next allocation --
                // for ever, while this loop waited for the worker's signal.
                // This is a trap in every way the stop cares about: the
                // registers are the guest's as it made the call, and nothing
                // here runs guest code until the park is lifted. The turn is
                // lent while it lasts, as it is for the waits below.
                if (__builtin_expect(machThreadsHonest(), 0) && !current_thread_ &&
                    main_suspends_.load(std::memory_order_acquire) > 0) {
                    const LentTurn parked = lendGuestTurn();
                    parkMainContext(interpreter);
                    regainGuestTurn(parked);
                }
                libc_.requestYield();
                if (!pumping_) pumpThreads(false);
                handOverGuestTurn();
                if (libc_.condGeneration(cond) != gen_at_wait) break;
                // A hosted signaller runs on a core of its own and needs
                // only the turn, which this lends for a millisecond at a
                // time; see pthread_join below, which waits the same way.
                const LentTurn lent = lendGuestTurn();
                {
                    std::unique_lock<std::mutex> lk(park_mutex_);
                    park_cv_.wait_for(lk, std::chrono::milliseconds(1));
                }
                regainGuestTurn(lent);
            }
            if (libc_.condGeneration(cond) == gen_at_wait && !expired()) {
                ++main_cond_waits_given_up_;
                if (main_cond_waits_given_up_ <= 8)
                    NSLog(@"ios32: a cond wait on the main context had no signal "
                          @"in %.1f s (cond %#x, from %#x); answered as a spurious "
                          @"wakeup",
                          kMainCondWaitSeconds, cond, cpu.lr() & ~1u);
            } else if (++main_cond_waits_signalled_ <= 4) {
                // Said for the first few, so a crawl can tell which apps wait
                // this way at all and for how long.
                NSLog(@"ios32: a cond wait on the main context was signalled "
                      @"after %.1f ms of handing over (cond %#x, from %#x)",
                      (CFAbsoluteTimeGetCurrent() - began) * 1000.0, cond,
                      cpu.lr() & ~1u);
            }
        }
        if (held_depth) {
            const uint32_t self = contextId();
            constexpr int kRetakeSpins = 4096;
            constexpr double kRetakeSeconds = 1.0;
            const double stop_at = CFAbsoluteTimeGetCurrent() + kRetakeSeconds;
            bool got = false;
            GuestMutex& m = *guestMutexMake(held_mtx);
            for (int spin = 0; spin < kRetakeSpins && !got; ++spin) {
                if (takeGuestMutexSlot(m, self)) {
                    // The guest's own depth back over the 1 the swap wrote;
                    // see reacquire above.
                    m.depth.store(held_depth, std::memory_order_relaxed);
                    got = true;
                }
                if (got) break;
                if (!pumping_) pumpThreads(false);
                handOverGuestTurn();
                if (CFAbsoluteTimeGetCurrent() >= stop_at) break;
            }
            if (!got) {
                // The same take-over the lock path ends with, and for the same
                // reason: a main context that cannot block and cannot have the
                // section has only the choice between the guest's guarantee
                // and the app.
                std::lock_guard<std::mutex> g(mutex_table_);
                const uint32_t was =
                    m.owner.exchange(self, std::memory_order_seq_cst);
                m.depth.store(held_depth, std::memory_order_relaxed);
                ++mutex_takeovers_;
                if (mutex_takeovers_ <= 8)
                    NSLog(@"ios32: main took a cond wait's mutex %#x back from "
                          @"%#x", held_mtx, was);
                if (GuestThread* h = threadForIdentity(was)) {
                    dropHeldCount(h->locks_held);
                }
            }
            main_locks_.fetch_add(1, std::memory_order_relaxed);
        }
        returnToGuest(interpreter, expired() ? kETimedOut : 0u);
        // How long this context has been asking the same question. The
        // generation is what a signal moves, so a run of these with it
        // unchanged is a spin and not progress.
        const uint64_t gen = libc_.condGeneration(cond);
        if (cond != main_wait_cond_ || gen != main_wait_gen_) {
            main_wait_cond_ = cond;
            main_wait_gen_ = gen;
            main_wait_spins_ = 0;
        } else if (++main_wait_spins_ > kMainWaitSpins && !anyGuestWorkPending()) {
            // Nothing of the guest's own left to advance, so whatever will
            // signal this is on a host thread -- and re-asking at thirty
            // million guest steps a second is a full core taken away from it.
            // Measured on a loaded machine: 55.8 million bridge calls over
            // 15 s here before a guest's SDK thread ran its first
            // instruction, with the turn never once handed over because a
            // thread still on its way to the trampoline has not asked for it.
            // See yieldGuestTurn.
            //
            // Short, and re-tested every time round: the signal is answered
            // within one of these.
            yieldGuestTurn(kMainWaitYield);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 78
    case 78: {
    if (sym == "_pthread_exit") {
        // The call that does not come back. There is no return address to
        // honour and the frames between here and the start routine are the
        // guest's to abandon, so the pc goes to the address that routine's own
        // `bx lr` would have reached: the thread then stops with
        // StopReason::Returned and the pump retires it exactly as it retires
        // one that ran off its own end. Anything less leaves it runnable, and
        // a thread re-entered after its exit runs code it has already left.
        endGuestThreadHere(cpu.r[0]);
        // A callback that ends this way still has to answer its native caller,
        // and the exit value is not an answer to what it was asked -- a
        // selector returning an object would be handing UIKit that pointer.
        // Nothing, which is what the failed-callback path gives too.
        Interpreter* root = current_thread_ ? current_thread_->interpreter.get() : nullptr;
        if (&interpreter != root) cpu.r[0] = 0;
        interpreter.cpu().pc() = kReturnSentinel;
        r.handled = true;
        return r;
    }
    }  // and on into case 79
    case 79: {
    if (sym == "_pthread_join") {
        // A join that returns before the thread has finished is not a
        // simplification, it is a lie the caller acts on: CRI shuts a server
        // down by setting a flag, signalling the thread, joining it, and then
        // freeing the work area it was using. Returning early lets the free
        // happen while the thread is still queued to run, and the next pump
        // executes it against memory that now belongs to something else.
        const uint32_t out = cpu.r[1];
        auto answer = [&](uint32_t value) {
            if (out && memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
                memory_.write<uint32_t>(out, value);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
        };
        // A join that parked here before comes back knowing the start of the
        // slot it began to wait for.
        uint64_t waited_for = 0;
        if (current_thread_) {
            if (current_thread_->joining == cpu.r[0]) waited_for = current_thread_->joining_run;
            current_thread_->joining = 0;
            current_thread_->joining_run = 0;
        }
        // A thread that ended unjoined and whose slot has gone to another:
        // the pthread_t is still that thread's and no other's, so this is
        // the thread meant, and it is answered at once with what it exited
        // with, whatever the thread now in its slot is doing. See
        // ended_unjoined_.
        uint32_t ended_value = 0;
        if (takeEndedUnjoined(cpu.r[0], &ended_value)) {
            answer(ended_value);
            return r;
        }
        GuestThread* target = threadForIdentity(cpu.r[0]);
        // The thread a parked join waited for is over and left nothing --
        // it was detached while it was waited for, and its slot has gone on.
        // The thread there now is not the one joined.
        if (waited_for && (!target || target->run != waited_for)) {
            answer(0);
            return r;
        }
        // The start of the slot the wait below is for.
        const uint64_t joined_run = target ? target->run : 0;
        auto over = [&] { return target->run != joined_run || target->done; };
        if (target && !target->done && target != current_thread_) {
            if (current_thread_) {
                // On a worker: park and re-enter until the other side is gone.
                current_thread_->joining = cpu.r[0];
                current_thread_->joining_run = joined_run;
                libc_.requestYield();
                if (interpreter.inCompiled()) interpreter.requestParkUnwind();
                r.handled = true;
                return r;
            }
            // On the main context: wait for it, the bridge and the turn lent,
            // with the pump and the handover between waits. Bounded, because a
            // thread that will never finish must not take the process with it.
            //
            // Not a spin: the target is on a core of its own and a round costs
            // it nothing but the bridge, which the handover gives back. What
            // the pump adds is the guest work that is not a thread, which the
            // target may be waiting on; the handover is for a framework's
            // thread, if one is waiting -- what the joined thread is parked on
            // may be its to signal. See handOverGuestTurn.
            //
            // A target with no host thread under it is one made after the
            // stop began, and nothing will run it. Bounded in rounds as well
            // as on the clock: a wait the park's notify cuts short is a
            // round.
            constexpr double kJoinSeconds = 2.0;
            const double give_up = CFAbsoluteTimeGetCurrent() + kJoinSeconds;
            for (int spin = 0; spin < 4096 && target->hosted && !over(); ++spin) {
                libc_.requestYield();
                if (!pumping_) pumpThreads();
                handOverGuestTurn();
                if (over()) break;
                const LentTurn lent = lendGuestTurn();
                std::unique_lock<std::mutex> lk(park_mutex_);
                park_cv_.wait_for(lk, std::chrono::milliseconds(1));
                lk.unlock();
                regainGuestTurn(lent);
                if (CFAbsoluteTimeGetCurrent() >= give_up) break;
            }
            if (!over())
                NSLog(@"ios32: pthread_join gave up on guest thread %#x",
                      target->identity);
        }
        // The slot went to another thread while this waited: the one joined
        // ended, and what it exited with is in the record made then.
        if (target && target->run != joined_run) {
            takeEndedUnjoined(cpu.r[0], &ended_value);
            answer(ended_value);
            return r;
        }
        // Joined, so nobody is owed it any more and its pthread_t is the
        // slot's to give to the next thread.
        if (target && target->done) target->joinable = false;
        // The value the thread exited with, for a joiner that asked for one.
        // Written rather than left alone even when there is nothing to give --
        // a pthread_t that names no thread, a join that gave up
        // -- because the cell a caller points here is a local it has not
        // written, and what it would read instead is whatever its own frame
        // last spilled there. A joiner takes that for a pointer.
        answer(target && target->done ? target->exit_value : 0);
        return r;
    }
    }  // and on into case 80
    case 80: {
    if (sym == "_pthread_detach") {
        // Nobody will join it, so nobody is owed its exit value: the record
        // of one that ended and whose slot has gone on is dropped, and the
        // thread in a slot -- running, or ended there -- is marked, so that
        // its pthread_t is not kept back when the slot is next taken. See
        // GuestThread::joinable.
        uint32_t unused = 0;
        if (!takeEndedUnjoined(cpu.r[0], &unused)) {
            if (GuestThread* target = threadForIdentity(cpu.r[0])) target->joinable = false;
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 81

    // The same comparator, run over a sorted array instead of an unsorted one.
    // Here too the key and the element are handed over at the addresses libc
    // would have used, because a comparator that reads its arguments'
    // surroundings -- and a metadata table's does, to reach the row a token
    // names -- is looking at real memory and not at a copy.
    case 81: {
    if (sym == "_bsearch") {
        uint32_t key = cpu.r[0], base = cpu.r[1], n = cpu.r[2], width = cpu.r[3];
        uint32_t compar = memory_.read<uint32_t>(cpu.sp());
        uint64_t span = static_cast<uint64_t>(n) * width;
        uint32_t found = 0;
        if (base && compar && width && n &&
            base + span <= GuestMemory::kAddressSpace) {
            std::string why;
            bool failed = false;
            {
                // Every probe a call of one GuestCalls: see the sorts below.
                GuestCalls calls(*this, compar, /*by_pointer=*/true, &why);
                std::vector<uint32_t> args{key, 0};
                const std::vector<uint32_t> none;
                uint32_t lo = 0, hi = n;
                while (lo < hi) {
                    uint32_t mid = lo + (hi - lo) / 2;
                    uint64_t rv = 0;
                    args[1] = base + mid * width;
                    if (!calls.call(args, none, &rv)) {
                        failed = true;
                        break;
                    }
                    int32_t order = static_cast<int32_t>(static_cast<uint32_t>(rv));
                    // An exception on its way out through the comparator
                    // reads as a zero, which is a find here as it always
                    // was: the search ends, and the return lands the
                    // exception.
                    if (order == 0) { found = base + mid * width; break; }
                    if (order < 0) hi = mid;
                    else lo = mid + 1;
                }
                // In the open, not in the destructor: see the sorts below.
                calls.finish();
            }
            if (failed) {
                r.error = "bsearch comparator: " + (why.empty() ? std::string("failed") : why);
                return r;
            }
        }
        returnToGuest(interpreter, found);
        r.handled = true;
        return r;
    }
    }  // and on into case 82

    // qsort_b is qsort with a block where the function pointer goes. The
    // sorting is the same; only how the comparator is entered differs, so the
    // two share the whole of it.
    case 82: {
    if (sym == "_qsort" || sym == "_qsort_b" || sym == "_qsort_r" || sym == "_heapsort" ||
        sym == "_heapsort_b" || sym == "_mergesort" || sym == "_mergesort_b") {
        uint32_t base = cpu.r[0], n = cpu.r[1], width = cpu.r[2], compar = cpu.r[3];
        const bool by_block = sym == "_qsort_b" || sym == "_heapsort_b" || sym == "_mergesort_b";
        // heapsort and mergesort answer an int where qsort answers nothing,
        // and mergesort is the stable one.
        const bool answers = sym != "_qsort" && sym != "_qsort_b" && sym != "_qsort_r";
        const bool stable = sym == "_mergesort" || sym == "_mergesort_b";
        const bool heap = sym == "_heapsort" || sym == "_heapsort_b";
        if (answers) cpu.r[0] = 0;
        // qsort_r's thunk comes before the comparator, which is then the fifth
        // argument, and is handed to it first -- where a block takes itself.
        const bool with_thunk = sym == "_qsort_r";
        const uint32_t thunk = with_thunk ? compar : 0;
        if (with_thunk) compar = memory_.read<uint32_t>(cpu.sp());
        const uint32_t block = by_block ? compar : 0;
        if (by_block) compar = compar ? blockInvokeOf(compar) : 0;
        uint64_t span = static_cast<uint64_t>(n) * width;
        if (!base || !compar || width == 0 || n < 2 ||
            base + span > GuestMemory::kAddressSpace || span > (64u << 20)) {
            cpu.pc() = cpu.lr() & ~1u;
            r.handled = true;
            return r;
        }
        // Every comparison is a call into the guest, between two elements
        // that are in the array at the time -- the comparator sees the real
        // addresses it would have seen from libc. Copying candidates into
        // scratch would be simpler and would quietly break any comparator
        // that looks at where its arguments live. See ios32/guest_sort.h.
        //
        // A comparison is about four times what the comparator costs, so
        // how many there are is most of what a sort costs: qsort is a
        // quicksort of Bentley and McIlroy's, where it was a heapsort -- on
        // the main thread of a guest that sorts every frame the sorts were a
        // ninth of everything it did, and a heapsort makes about 2 n log2 n
        // comparisons whatever it is given, a sorted array included.
        bool failed = false, unwound = false;
        std::string why;
        auto at = [&](uint32_t i) { return base + i * width; };
        // A block's invoke takes the literal where a function takes its
        // first argument, which is the one difference between the two. Made
        // once, and the two elements written into it for each comparison.
        std::vector<uint32_t> args = by_block     ? std::vector<uint32_t>{block, 0, 0}
                                     : with_thunk ? std::vector<uint32_t>{thunk, 0, 0}
                                                  : std::vector<uint32_t>{0, 0};
        const size_t first = args.size() - 2;
        const std::vector<uint32_t> none;
        // mergesort's cell, taken before the comparisons begin and given
        // back after: the heap is the bridge's, and between two comparisons
        // the bridge's section is the guest's run's to give up (GuestCalls).
        uint32_t held = 0;
        if (stable) {
            held = libc_.heap().alloc(width);
            if (!held) {
                cpu.r[0] = static_cast<uint32_t>(-1);
                cpu.pc() = cpu.lr() & ~1u;
                r.handled = true;
                return r;
            }
        }
        {
            // Every comparison a call of one GuestCalls: the call slice, the
            // interpreter, the section given up and the bookkeeping, once for
            // the sort and not once for each comparison, which was three
            // quarters of what a comparison cost.
            GuestCalls calls(*this, compar, /*by_pointer=*/true, &why);
            // The comparator's answer for two elements where they lie: its
            // order, read as the int it is. A failed call stops the sort.
            auto order = [&](uint32_t x, uint32_t y) -> int {
                if (failed) return 0;
                uint64_t rv = 0;
                args[first] = x;
                args[first + 1] = y;
                if (!calls.call(args, none, &rv)) {
                    failed = true;
                    return 0;
                }
                // An exception on its way out through the comparator to a
                // @catch outside the sort: the call reads as one that answered
                // nought, and it is not one. A device's sort is unwound with
                // the comparator's frame, so this one stops here, and the
                // return below lands the exception. See returnToGuest.
                //
                // Told by the calls having ended at it (GuestCalls::ended),
                // which is this comparator's own stop. Not by asking the libc
                // bridge whether an exception is waiting: that is the
                // session's, another thread's raise sets it, and between two
                // calls the bridge's section that guards it is not this
                // thread's.
                if (calls.ended()) {
                    failed = true;
                    unwound = true;
                    return 0;
                }
                const int32_t v = static_cast<int32_t>(static_cast<uint32_t>(rv));
                return v < 0 ? -1 : v > 0;
            };
            auto cmp = [&](uint32_t i, uint32_t j) { return order(at(i), at(j)); };
            if (stable) {
                // A binary insertion: each element is lifted into a cell of the
                // guest heap -- so the comparator still sees a guest address --
                // and put back after the last element that does not sort after
                // it, which is what keeps equal elements in their order.
                for (uint32_t i = 1; i < n && !failed; ++i) {
                    memcpy(memory_.host(held), memory_.host(at(i)), width);
                    uint32_t lo = 0, hi = i;
                    while (lo < hi && !failed) {
                        const uint32_t mid = (lo + hi) / 2;
                        if (order(held, at(mid)) < 0) hi = mid;
                        else lo = mid + 1;
                    }
                    if (failed) break;
                    if (lo < i) {
                        memmove(memory_.host(at(lo + 1)), memory_.host(at(lo)), static_cast<size_t>(i - lo) * width);
                        memcpy(memory_.host(at(lo)), memory_.host(held), width);
                    }
                }
            } else {
                auto swap = [&](uint32_t i, uint32_t j) {
                    if (i == j) return;
                    uint8_t* a = static_cast<uint8_t*>(memory_.host(at(i)));
                    uint8_t* b = static_cast<uint8_t*>(memory_.host(at(j)));
                    std::swap_ranges(a, a + width, b);
                };
                if (heap) heapsortGuestRange(0, n, cmp, swap, failed);
                else quicksortGuestRange(0, n, guestSortDepthBound(n), cmp, swap, failed);
            }
            // The epilogue here, in the open, and not in the destructor: it
            // runs the guest's render callbacks and pumps its threads, and
            // what those throw goes up through this trap as it went up
            // through a callGuest. A destructor is noexcept.
            calls.finish();
        }
        if (held) libc_.heap().free(held);
        // Stopped by an exception on its way to a handler outside: not a
        // failure of the sort's, which answers as an unwound one does.
        if (failed && !unwound) {
            r.error = std::string(sym.c_str() + 1) + " comparator: " + (why.empty() ? std::string("failed") : why);
            return r;
        }
        returnToGuest(interpreter, cpu.r[0]);
        r.handled = true;
        return r;
    }
    }  // and on into case 83

    // What NSDictionaryOfVariableBindings expands to: the macro stringifies
    // its arguments and passes the names as one comma-separated string, then
    // the objects themselves, nil-terminated. So the function's whole job is
    // to pair the two up -- and it is variadic, which is why the generator
    // could not have it and why the guest's own argument order has to be
    // walked here.
    //
    // Four of the staged apps import it. Auto Layout's visual format language
    // is unusable without it: every -constraintsWithVisualFormat: call is
    // handed the dictionary this returns, and a nil one names no views at all.
    case 83: {
    if (sym == "__NSDictionaryOfVariableBindings") {
        // The names arrive as an NSString and not as a C string. The macro
        // writes `@"a, b"` and the compiler emits the address of the CFString
        // literal itself -- four words whose first is the isa the loader binds
        // -- so reading bytes there spelled out whatever that pointer happens
        // to be, and @(...) answered nil for it.
        //
        // A guest can fail to start at all on it: a view's -initWithCoder:
        // that asks for NSDictionaryOfVariableBindings of one ivar while the
        // main nib is being decoded handed the dictionary subscript below a
        // nil key, and the raise came out through -[UIClassSwapper
        // initWithCoder:] with the app's first screen half built.
        std::string names;
        id named = (id)objectFor(cpu.r[0]);
        if (named && messageable(named) &&
            [named isKindOfClass:objc_getClass("NSString")]) {
            names = [(NSString*)named UTF8String];
        } else if (!named) {
            // Nothing this side knows at that address: read it the old way, in
            // case a caller really did pass a C string.
            names = guestString(cpu.r[0]);
        }
        NSMutableDictionary* out = [NSMutableDictionary dictionary];
        size_t at = 0, taken = 0;
        // r1..r3 and then the stack, which is where a guest's variadic
        // arguments go on this ABI.
        auto nextArg = [&](size_t i) -> uint32_t {
            return i < 3 ? cpu.r[1 + i]
                         : memory_.read<uint32_t>(cpu.sp() +
                                               static_cast<uint32_t>(i - 3) * 4);
        };
        while (at <= names.size()) {
            const size_t comma = names.find(',', at);
            std::string one = names.substr(
                at, comma == std::string::npos ? std::string::npos : comma - at);
            // The macro's stringification keeps whatever spacing the source
            // had, and `@"a, b"` is what a person writes.
            const size_t first = one.find_first_not_of(" \t\n");
            const size_t last = one.find_last_not_of(" \t\n");
            if (first != std::string::npos) {
                one = one.substr(first, last - first + 1);
                // Stops at the first nil, the way the callee's own va_arg
                // loop does -- a name with no object is the end of the list
                // and not a mapping to nothing.
                const uint32_t h = nextArg(taken++);
                if (!h) break;
                id v = (id)objectFor(h);
                if (!v) break;
                // A name that is not text is not a name. @() answers nil for
                // bytes that are not UTF-8, and a nil key is what the
                // subscript below raises on -- which is the whole of how this
                // was found, so it is also the thing that must not come back.
                NSString* key = @(one.c_str());
                if (!key) break;
                out[key] = v;
            }
            if (comma == std::string::npos) break;
            at = comma + 1;
        }
        returnToGuest(interpreter, handleFor((void*)out));
        r.handled = true;
        return r;
    }
    }  // and on into case 84
