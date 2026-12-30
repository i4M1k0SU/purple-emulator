// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: libdispatch.
        if (sym == "_dispatch_group_enter" || sym == "_dispatch_group_leave") {
            const uint32_t g = cpu.r[0];
            if (dispatch_groups_.count(g)) {
                uint32_t n = memory_.read<uint32_t>(g);
                if (sym == "_dispatch_group_enter") ++n;
                else if (n) --n;
                memory_.write<uint32_t>(g, n);
                if (!n) runGroupWaiters(g);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_group_async") {
            // group, queue, block -- the block is copied for the same reason
            // dispatch_async's is, and the group is left one short until it
            // has run.
            // Held by the queue until it has run, as dispatch_async's is.
            const uint32_t g = cpu.r[0];
            bool held = false;
            if (const uint32_t copy = retainGuestBlock(cpu.r[2], false, &held)) {
                const bool known = dispatch_groups_.count(g) != 0;
                if (known) memory_.write<uint32_t>(g, memory_.read<uint32_t>(g) + 1);
                startAsyncBlock(cpu.r[1], copy, held, known ? g : 0);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_group_notify") {
            // group, queue, block. Run now if the group is already empty --
            // which is what the real one does too -- and remembered against
            // the group otherwise.
            // Held until it has run, whether it waits behind the group or
            // goes now.
            const uint32_t g = cpu.r[0];
            bool held = false;
            const uint32_t copy = retainGuestBlock(cpu.r[2], false, &held);
            if (!copy) {
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            if (!dispatch_groups_.count(g) || memory_.read<uint32_t>(g) == 0) {
                startAsyncBlock(cpu.r[1], copy, held);
            } else {
                group_waiters_[g].push_back({cpu.r[1], copy, held});
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // A block handed to dispatch_block_create, which wraps nothing: the
        // block object is the block (see dispatch_block_create below), so
        // what can be known of it is where it was put. Notified at once
        // rather than when it has run, and never cancelled.
        if (sym == "_dispatch_block_notify" || sym == "_dispatch_block_cancel" ||
            sym == "_dispatch_block_testcancel") {
            if (sym == "_dispatch_block_notify") {
                bool held = false;
                const uint32_t copy = retainGuestBlock(cpu.r[2], false, &held);
                if (copy) startAsyncBlock(cpu.r[1], copy, held);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // And waited for until it has run, wherever it was put: on the FIFO,
        // out on a thread of its own, or being run by another context. Zero
        // once it has finished, and KERN_OPERATION_TIMED_OUT, as
        // dispatch_group_wait answers, past the deadline -- at once for
        // DISPATCH_TIME_NOW. The timeout is 64 bits from r1, as the
        // semaphore wait's is.
        //
        // A guest thread waits as at a semaphore: put back to try the trap
        // again, its first look's deadline kept. The main context waits where
        // it is (waitOnMain), and having given up a wait with no deadline
        // goes on as if the block were done.
        //
        // One that was never submitted anywhere is done at once, where
        // libdispatch would wait until it is performed. On purpose: a block
        // the guest calls itself is performed too, and reaches no trap, so
        // this side cannot tell it from one never submitted -- and a caller
        // that ran it and then waited would wait for good.
        //
        // It used to drain the FIFO's queue 0 and answer 0, whatever became
        // of the block: written when every queued block ran on one context
        // and a drain was as good as a wait.
        if (sym == "_dispatch_block_wait") {
            constexpr uint32_t kTimedOut = 49;  // KERN_OPERATION_TIMED_OUT
            constexpr uint64_t kNow = 0, kForever = ~0ull;
            const uint32_t block = cpu.r[0];
            const uint64_t when =
                static_cast<uint64_t>(cpu.r[1]) | (static_cast<uint64_t>(cpu.r[2]) << 32);
            auto now = [] {
                struct timeval tv;
                gettimeofday(&tv, nullptr);
                return tv.tv_sec + tv.tv_usec / 1e6;
            };
            auto answer = [&](uint32_t v) {
                if (current_thread_) {
                    current_thread_->wait_block = 0;
                    current_thread_->wait_block_deadline = 0.0;
                }
                returnToGuest(interpreter, v);
                r.handled = true;
                return r;
            };
            runQueue(0);
            // A serial queue's next block goes out when the one before it
            // has ended; asked here as well as at the pump's drains.
            reapThreadedQueues();
            if (!blockStillOwed(block)) return answer(0);
            if (when == kNow) return answer(kTimedOut);
            const double deadline = when == kForever ? 0.0 : when / 1e9;
            if (GuestThread* t = current_thread_) {
                if (t->wait_block != block) {
                    t->wait_block = block;
                    t->wait_block_deadline = deadline;
                }
                if (t->wait_block_deadline != 0.0 && now() >= t->wait_block_deadline)
                    return answer(kTimedOut);
                libc_.requestYield();
                if (interpreter.inCompiled()) {
                    ++spurious_wakes_;
                    interpreter.requestParkUnwind();
                }
                r.handled = true;
                return r;
            }
            if (waitOnMain(interpreter, "a block", block, deadline,
                           [&] { return !blockStillOwed(block); }))
                return answer(0);
            return answer(deadline != 0.0 ? kTimedOut : 0);
        }
        // Until everything the group is owed has run, wherever it was put: a
        // block entered into it, and an enter not yet left. Zero then, and
        // KERN_OPERATION_TIMED_OUT past the deadline -- at once for
        // DISPATCH_TIME_NOW. The two waits of dispatch_block_wait.
        //
        // It used to drain the FIFO and answer whether that had emptied the
        // group, which was a wait when every queued block ran on one context.
        // A group whose blocks were out on threads of their own was "timed
        // out" at once however long the caller had said it would wait, and
        // the caller, which had said for ever, went on with their work half
        // done.
        if (sym == "_dispatch_group_wait") {
            constexpr uint32_t kTimedOut = 49;  // KERN_OPERATION_TIMED_OUT
            constexpr uint64_t kNow = 0, kForever = ~0ull;
            const uint32_t g = cpu.r[0];
            const uint64_t when =
                static_cast<uint64_t>(cpu.r[1]) | (static_cast<uint64_t>(cpu.r[2]) << 32);
            auto empty = [&] {
                return !dispatch_groups_.count(g) || memory_.read<uint32_t>(g) == 0;
            };
            auto answer = [&](uint32_t v) {
                if (current_thread_) {
                    current_thread_->wait_block = 0;
                    current_thread_->wait_block_deadline = 0.0;
                }
                returnToGuest(interpreter, v);
                r.handled = true;
                return r;
            };
            runQueue(0);
            reapThreadedQueues();
            if (empty()) return answer(0);
            if (when == kNow) return answer(kTimedOut);
            const double deadline = when == kForever ? 0.0 : when / 1e9;
            if (GuestThread* t = current_thread_) {
                // A group's word is never a block's, so the two waits share
                // the thread's record of what it is at.
                if (t->wait_block != g) {
                    t->wait_block = g;
                    t->wait_block_deadline = deadline;
                }
                if (t->wait_block_deadline != 0.0 &&
                    dispatchNow() / 1e9 >= t->wait_block_deadline)
                    return answer(kTimedOut);
                libc_.requestYield();
                if (interpreter.inCompiled()) {
                    ++spurious_wakes_;
                    interpreter.requestParkUnwind();
                }
                r.handled = true;
                return r;
            }
            return answer(waitOnMain(interpreter, "dispatch group", g, deadline, empty)
                              ? 0 : kTimedOut);
        }
        // A block with a quality-of-service label on it. Nothing here has a
        // second priority to give it, so the label is dropped and the block
        // is the block -- which is what its callers do with the result:
        // hand it to dispatch_async or call it.
        if (sym == "_dispatch_block_create" ||
            sym == "_dispatch_block_create_with_qos_class") {
            const uint32_t block =
                sym == "_dispatch_block_create" ? cpu.r[1] : cpu.r[3];
            // The guest's to Block_release, as the real one's answer is.
            returnToGuest(interpreter, retainGuestBlock(block));
            r.handled = true;
            return r;
        }
        // Once, and everyone else waits for it to have happened.
        //
        // The predicate is a guest long, four bytes wide here, and the value
        // that means done is ~0 rather than 1: the fast path the compiler
        // inlines in front of this call compares against that and nothing
        // else. dispatch_once_f is the same with a function and a context,
        // which is what Swift's runtime uses for its one-time initialisers.
        //
        // It used to be marked done before the block ran, which kept a block
        // that re-enters its own predicate from recursing -- and let a second
        // thread arriving while the first was still inside it go straight
        // past and use whatever the block had not finished making: a shared
        // instance still nil, a table half built. libdispatch keeps the
        // latecomers until the block returns, and every +sharedInstance
        // written with it counts on that; a launch that asks for one
        // singleton from several threads at once -- seven is not unusual -- is
        // where it shows.
        //
        // So 0 is not started, kOnceRunning is running, ~0 is done. A guest
        // thread that finds it running is put back to try the trap again
        // later, as a semaphore wait is; the main context waits here, pumping
        // the threads that can finish it (waitForOnceRunner). The context
        // already running it is the block re-entering itself, which a device
        // deadlocks on, and is let through as before. A block that does not
        // come back -- a raise, a session ending -- still leaves the predicate
        // done.
        //
        // libc++'s std::call_once is answered here too: its out-of-line half
        // is this call by another name (see kCxxSync).
        if (sym == "_dispatch_once" || sym == "_dispatch_once_f") {
            constexpr uint32_t kOnceRunning = 1;
            const bool with_function = sym == "_dispatch_once_f";
            const uint32_t pred = cpu.r[0];
            if (!pred || memory_.regionEnd(pred) < static_cast<uint64_t>(pred) + 4) {
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            const uint32_t state = memory_.read<uint32_t>(pred);
            if (state == kOnceRunning) {
                const OnceWait waited =
                    waitForOnceRunner(interpreter, pred, "dispatch_once", [&] {
                        return memory_.read<uint32_t>(pred) == kOnceRunning;
                    });
                if (waited != OnceWait::Again) returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            if (state == ~0u) {
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            memory_.write<uint32_t>(pred, kOnceRunning);
            {
                std::lock_guard<std::mutex> held(once_mutex_);
                once_runners_[pred] = (const void*)current_thread_;
            }
            // Counted for this host thread while the block runs; see
            // onces_here_ and runQueuedBlocks.
            ++onces_here_;
            struct Done {
                ObjCBridge& b;
                uint32_t pred;
                ~Done() {
                    --onces_here_;
                    b.memory_.write<uint32_t>(pred, ~0u);
                    std::lock_guard<std::mutex> held(b.once_mutex_);
                    b.once_runners_.erase(pred);
                }
            } done{*this, pred};
            if (!with_function) {
                callGuestBlock(0, cpu.r[1]);
            } else {
                std::string why;
                uint64_t out = 0;
                if (!callGuestPointer(cpu.r[2], {cpu.r[1]}, {}, &out, &why)) {
                    r.error = "dispatch_once_f: " + why;
                    return r;
                }
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // ---- dispatch time
        //
        // A dispatch_time_t is 64 bits and goes in a register *pair starting
        // wherever the next argument would have started*: iOS aligns a 64-bit
        // type to four bytes rather than eight, so nothing is rounded up to an
        // even register. dispatch_semaphore_wait is the plainest witness --
        // pop'n's `wait(sema, DISPATCH_TIME_FOREVER)` loads r1 and r2 with
        // ~0, not r2 and r3.
        constexpr uint64_t kTimeNow = 0, kTimeForever = ~0ull;
        auto time64 = [&](int first) {
            return static_cast<uint64_t>(cpu.r[first]) |
                   (static_cast<uint64_t>(cpu.r[first + 1]) << 32);
        };
        if (sym == "_dispatch_time") {
            const uint64_t base = time64(0);
            const int64_t delta = static_cast<int64_t>(time64(2));
            uint64_t out = kTimeForever;
            if (base != kTimeForever) {
                const uint64_t from = base == kTimeNow ? dispatchNow() : base;
                // A delta that would take the deadline below the epoch is one
                // that has already passed, and 0 is the value meaning exactly
                // that -- saturating rather than wrapping, because a wrapped
                // deadline is an enormous one and the wait would never end.
                out = (delta < 0 && static_cast<uint64_t>(-delta) > from)
                          ? kTimeNow
                          : from + static_cast<uint64_t>(delta);
            }
            returnToGuest(interpreter, static_cast<uint32_t>(out));
            cpu.r[1] = static_cast<uint32_t>(out >> 32);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_after") {
            // (when, queue, block): the time takes r0/r1, so the queue is r2
            // and the block r3.
            const uint64_t when = time64(0);
            bool held = false;
            const uint32_t copy = retainGuestBlock(cpu.r[3], false, &held);
            // FOREVER means never, and a block queued for never is a block
            // held for the rest of the session. Dropped instead, which is
            // what it amounts to and costs no memory to say -- and given back
            // at once, as nothing will ever run it.
            if (copy && when != kTimeForever) {
                queueAfter(cpu.r[2], copy, when / 1e9, held);
            } else {
                queueLetGoOf(copy, held);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // A deadline on the wall clock. Every dispatch_time_t here is already
        // unix-epoch nanoseconds (see dispatchNow), so what sets walltime
        // apart on a device -- following the clock when somebody changes it --
        // is the one property this cannot need. (when, delta): the delta is
        // r1:r2, iOS putting a 64-bit argument in the next two words whatever
        // their parity. A null timespec is now.
        if (sym == "_dispatch_walltime") {
            const uint32_t ts = cpu.r[0];
            const int64_t delta = static_cast<int64_t>(
                static_cast<uint64_t>(cpu.r[1]) | (static_cast<uint64_t>(cpu.r[2]) << 32));
            uint64_t from = dispatchNow();
            if (ts && memory_.regionEnd(ts) >= static_cast<uint64_t>(ts) + 8) {
                const int64_t sec = static_cast<int32_t>(memory_.read<uint32_t>(ts));
                const int64_t nsec = static_cast<int32_t>(memory_.read<uint32_t>(ts + 4));
                const int64_t ns = sec * 1000000000ll + nsec;
                from = ns > 0 ? static_cast<uint64_t>(ns) : 1;
            }
            uint64_t out = kTimeForever;
            if (delta != INT64_MAX) {
                out = (delta < 0 && static_cast<uint64_t>(-delta) >= from)
                          ? 1  // already passed, and not 0, which means "now"
                          : from + static_cast<uint64_t>(delta);
            }
            returnToGuest(interpreter, static_cast<uint32_t>(out));
            cpu.r[1] = static_cast<uint32_t>(out >> 32);
            r.handled = true;
            return r;
        }

        // ---- the function forms, and calls with arguments on a queue
        //
        // Every queue here carries blocks: the FIFO, a thread's hand-off and
        // a group's count all hold a literal and call its invoke with the
        // literal as the one argument. The _f forms hand over a function and
        // a context instead, and dispatch_io's handlers take arguments of
        // their own, so each becomes a literal this side builds whose invoke
        // is a trap -- this one -- that puts the words it was built with in
        // r0-r3 and branches to the function, leaving the return address the
        // caller of the invoke left. To every queue it is an ordinary block.
        if (sym == "_dispatch_ios32_call") {
            const uint32_t lit = cpu.r[0];
            auto of_source = dispatch_source_calls_.find(lit);
            if (of_source == dispatch_source_calls_.end() && !dispatch_calls_.count(lit)) {
                r.error = "a dispatch call literal this side did not make";
                return r;
            }
            const uint32_t fn = memory_.read<uint32_t>(lit + 20);
            for (uint32_t i = 0; i < 4; ++i) cpu.r[i] = memory_.read<uint32_t>(lit + 24 + i * 4);
            // A source's handler is handed the source's context, read now:
            // dispatch_set_context may come after the handler was set, or
            // between two firings.
            if (of_source != dispatch_source_calls_.end()) {
                auto context = dispatch_contexts_.find(of_source->second);
                cpu.r[0] = context == dispatch_contexts_.end() ? 0 : context->second;
            }
            cpu.pc() = fn & ~1u;
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_async_f" || sym == "_dispatch_barrier_async_f") {
            // (queue, context, function)
            if (const uint32_t call = dispatchCall(cpu.r[2], {cpu.r[1]}))
                startAsyncBlock(cpu.r[0], call);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_group_async_f") {
            // (group, queue, context, function), left one short the way
            // dispatch_group_async leaves it.
            const uint32_t g = cpu.r[0];
            if (const uint32_t call = dispatchCall(cpu.r[3], {cpu.r[2]})) {
                const bool known = dispatch_groups_.count(g) != 0;
                if (known) memory_.write<uint32_t>(g, memory_.read<uint32_t>(g) + 1);
                startAsyncBlock(cpu.r[1], call, false, known ? g : 0);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_after_f") {
            // (when, queue, context, function): the time is r0:r1, so the
            // function is the first stack word.
            const uint64_t when = time64(0);
            const uint32_t fn = memory_.read<uint32_t>(cpu.sp());
            if (when != kTimeForever) {
                if (const uint32_t call = dispatchCall(fn, {cpu.r[3]}))
                    queueAfter(cpu.r[2], call, when / 1e9, false);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_sync_f" || sym == "_dispatch_barrier_sync_f") {
            // (queue, context, function), after the queue's earlier work as
            // dispatch_sync does it.
            const uint32_t q = cpu.r[0], context = cpu.r[1], fn = cpu.r[2];
            runQueue(q);
            const uint32_t was = current_queue_;
            current_queue_ = q;
            std::string why;
            if (!callGuest(fn, {context}, {}, nullptr, &why))
                NSLog(@"ios32: %s on queue %#x FAILED: %s", sym.c_str(), q, why.c_str());
            current_queue_ = was;
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_apply_f") {
            // (iterations, queue, context, function(context, index)), done now
            // for dispatch_apply's reason.
            const uint32_t iterations = cpu.r[0], queue = cpu.r[1];
            const uint32_t context = cpu.r[2], fn = cpu.r[3];
            const uint32_t was = current_queue_;
            current_queue_ = queue;
            std::string why;
            bool ok = true;
            for (uint32_t i = 0; i < iterations && ok; ++i)
                ok = callGuest(fn, {context, i}, {}, nullptr, &why);
            current_queue_ = was;
            if (!ok) {
                r.error = "dispatch_apply_f: " + why;
                return r;
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }

        // ---- contexts, queue attributes and the rest of a queue's questions
        if (sym == "_dispatch_set_context") {
            dispatch_contexts_[cpu.r[0]] = cpu.r[1];
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_get_context") {
            auto it = dispatch_contexts_.find(cpu.r[0]);
            returnToGuest(interpreter, it == dispatch_contexts_.end() ? 0 : it->second);
            r.handled = true;
            return r;
        }
        // The finalizer runs when the object is destroyed, and no dispatch
        // object here is: see _dispatch_release.
        if (sym == "_dispatch_set_finalizer_f") {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_queue_get_specific") {
            // (queue, key): the named queue's value rather than the current
            // one's, and no further than that queue, as dispatch_get_specific.
            uint32_t value = 0;
            auto q = queue_specifics_.find(cpu.r[0]);
            if (cpu.r[1] && q != queue_specifics_.end()) {
                auto k = q->second.find(cpu.r[1]);
                if (k != q->second.end()) value = k->second;
            }
            returnToGuest(interpreter, value);
            r.handled = true;
            return r;
        }
        // A quality of service and an autorelease frequency are both about
        // which thread and how often, and nothing here schedules by either:
        // the attribute comes back as it went in, which keeps a concurrent
        // one concurrent and an inactive one inactive.
        if (sym == "_dispatch_queue_attr_make_with_qos_class" ||
            sym == "_dispatch_queue_attr_make_with_autorelease_frequency") {
            returnToGuest(interpreter, cpu.r[0]);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_queue_attr_make_initially_inactive") {
            const uint32_t attr = allocGuest(4);
            if (attr) {
                memory_.write<uint32_t>(attr, 0);
                inactive_attrs_[attr] = cpu.r[0];
            }
            returnToGuest(interpreter, attr);
            r.handled = true;
            return r;
        }
        // An inactive queue's first activation, or a source's: both were made
        // suspended once and this is what lets them go. A second activation
        // does nothing, as on a device.
        if (sym == "_dispatch_activate") {
            const uint32_t q = cpu.r[0];
            const bool first = inactive_queues_.erase(q) ||
                               (dispatch_sources_.count(q) && activated_sources_.insert(q).second);
            if (first) {
                uint32_t& depth = queue_suspends_[q];
                if (depth && --depth == 0) {
                    installSourceNamed(q);
                    queueResumed();
                }
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_queue_get_qos_class") {
            // (queue, &relative_priority). The main queue is user-interactive,
            // everything else the default class.
            if (cpu.r[1] && memory_.regionEnd(cpu.r[1]) >= static_cast<uint64_t>(cpu.r[1]) + 4)
                memory_.write<uint32_t>(cpu.r[1], 0);
            returnToGuest(interpreter, cpu.r[0] == main_queue_ ? 0x21u : 0x15u);
            r.handled = true;
            return r;
        }
        // An assertion that fails ends the process; one this side cannot judge
        // is one it passes. Which queue a guest thread is on is answerable
        // only inside callGuestBlock, and a crash on a guess would be worse
        // than the check the app chose to make.
        if (sym == "_dispatch_assert_queue$V2" || sym == "_dispatch_assert_queue_barrier" ||
            sym == "_dispatch_assert_queue_not$V2") {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }

        // ---- the rest of a source
        if (sym == "_dispatch_source_get_data" || sym == "_dispatch_source_get_handle" ||
            sym == "_dispatch_source_get_mask" || sym == "_dispatch_source_testcancel") {
            auto it = dispatch_sources_.find(cpu.r[0]);
            uint32_t v = 0;
            if (it != dispatch_sources_.end()) {
                const DispatchSource& src = it->second;
                v = sym == "_dispatch_source_get_data"     ? src.data
                    : sym == "_dispatch_source_get_handle" ? src.handle
                    : sym == "_dispatch_source_get_mask"   ? src.mask
                                                           : (src.cancelled ? 1u : 0u);
            }
            returnToGuest(interpreter, v);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_source_merge_data") {
            auto it = dispatch_sources_.find(cpu.r[0]);
            if (it != dispatch_sources_.end() && !it->second.cancelled) {
                DispatchSource& src = it->second;
                const uint32_t v = cpu.r[1];
                switch (src.kind) {
                    case DispatchSource::Kind::DataAdd: src.pending += v; break;
                    case DispatchSource::Kind::DataOr: src.pending |= v; break;
                    case DispatchSource::Kind::DataReplace: src.pending = v; break;
                    default: break;
                }
                // Zero merged into an ADD or an OR source delivers nothing, and
                // the real one does not fire for it either.
                if (src.fedByTheGuest() &&
                    (v || src.kind == DispatchSource::Kind::DataReplace))
                    src.merged = true;
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_source_set_registration_handler") {
            auto it = dispatch_sources_.find(cpu.r[0]);
            if (it != dispatch_sources_.end()) {
                // Kept by the source for good, as its handlers are below.
                const uint32_t copy = retainGuestBlock(cpu.r[1]);
                it->second.registration = copy;
                it->second.registered = false;
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }

        // ---- dispatch_data
        //
        // One contiguous run of guest memory behind a handle. Made and copied
        // here and never freed: dispatch_release does nothing for any object
        // (see it), and under ARC the guest's retains and releases of one of
        // these never reach this side at all.
        auto invokeOf = [&](uint32_t block) -> uint32_t {
            const uint64_t end = memory_.regionEnd(block);
            return block && end > block && end - block >= kGuestBlockHeader
                       ? memory_.read<uint32_t>(block + 12)
                       : 0;
        };
        auto dataOf = [&](uint32_t d) -> const DispatchData* {
            auto it = dispatch_data_.find(d);
            return it == dispatch_data_.end() ? nullptr : &it->second;
        };
        if (sym == "_dispatch_data_create") {
            // (buffer, size, queue, destructor)
            const uint32_t buf = cpu.r[0], size = cpu.r[1], queue = cpu.r[2];
            const uint32_t destructor = cpu.r[3];
            if (!size || !buf) {
                returnToGuest(interpreter, data_empty_ ? data_empty_ : makeDispatchData(0, 0));
                r.handled = true;
                return r;
            }
            if (memory_.regionEnd(buf) < static_cast<uint64_t>(buf) + size) {
                r.error = "dispatch_data_create: the buffer is not in mapped memory";
                return r;
            }
            uint32_t at = buf;
            // FREE hands the malloc'd buffer over, so it is kept as it is.
            // Anything else is copied: the default means the caller keeps its
            // buffer, MUNMAP's mapping is left to the session, and a block of
            // the guest's own is told it may let go.
            if (!destructor || destructor != data_destructor_free_) {
                at = libc_.heap().alloc(size);
                if (!at) {
                    r.error = "dispatch_data_create: no guest memory for the copy";
                    return r;
                }
                memcpy(memory_.host(at), memory_.host(buf), size);
                if (destructor && destructor != data_destructor_munmap_) {
                    bool held = false;
                    const uint32_t copy = retainGuestBlock(destructor, false, &held);
                    if (copy) startAsyncBlock(queue ? queue : main_queue_, copy, held);
                }
            }
            returnToGuest(interpreter, makeDispatchData(at, size));
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_data_get_size") {
            const DispatchData* d = dataOf(cpu.r[0]);
            returnToGuest(interpreter, d ? d->size : 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_data_create_map") {
            // (data, &buffer, &size): the one region it already is.
            const DispatchData* d = dataOf(cpu.r[0]);
            for (int i = 1; i <= 2; ++i) {
                const uint32_t out = cpu.r[i];
                if (out && memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4)
                    memory_.write<uint32_t>(out, d ? (i == 1 ? d->addr : d->size) : 0);
            }
            returnToGuest(interpreter, d ? cpu.r[0] : 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_data_create_subrange") {
            // (data, offset, length), clamped to what is there.
            const DispatchData* d = dataOf(cpu.r[0]);
            uint32_t v = 0;
            if (d) {
                const uint32_t off = std::min(cpu.r[1], d->size);
                const uint32_t len = std::min(cpu.r[2], d->size - off);
                v = len ? makeDispatchData(d->addr + off, len)
                        : (data_empty_ ? data_empty_ : makeDispatchData(0, 0));
            }
            returnToGuest(interpreter, v);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_data_create_concat") {
            const DispatchData* a = dataOf(cpu.r[0]);
            const DispatchData* b = dataOf(cpu.r[1]);
            if (!a || !b) {
                r.error = "dispatch_data_create_concat: not a data object this side made";
                return r;
            }
            const DispatchData da = *a, db = *b;
            uint32_t at = 0;
            if (da.size + db.size) {
                at = libc_.heap().alloc(da.size + db.size);
                if (!at) {
                    r.error = "dispatch_data_create_concat: no guest memory";
                    return r;
                }
                if (da.size) memcpy(memory_.host(at), memory_.host(da.addr), da.size);
                if (db.size) memcpy(memory_.host(at + da.size), memory_.host(db.addr), db.size);
            }
            returnToGuest(interpreter, makeDispatchData(at, da.size + db.size));
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_data_copy_region") {
            // (data, location, &offset): the region holding the location is
            // the whole object, which starts at 0.
            const DispatchData* d = dataOf(cpu.r[0]);
            if (cpu.r[2] && memory_.regionEnd(cpu.r[2]) >= static_cast<uint64_t>(cpu.r[2]) + 4)
                memory_.write<uint32_t>(cpu.r[2], 0);
            returnToGuest(interpreter, d ? cpu.r[0] : 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_data_apply") {
            // (data, applier(region, offset, buffer, size) -> bool), called now
            // for each region -- here the one -- and answering whether the
            // applier went through all of them.
            const DispatchData* d = dataOf(cpu.r[0]);
            const uint32_t block = cpu.r[1], invoke = invokeOf(cpu.r[1]);
            if (!d || !invoke) {
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            if (!d->size) {
                returnToGuest(interpreter, 1);
                r.handled = true;
                return r;
            }
            const DispatchData region = *d;
            uint64_t result = 0;
            std::string why;
            if (!callGuest(invoke, {block, cpu.r[0], 0, region.addr}, {region.size}, &result,
                           &why)) {
                r.error = "dispatch_data_apply: " + why;
                return r;
            }
            returnToGuest(interpreter, (result & 0xFF) ? 1 : 0);
            r.handled = true;
            return r;
        }

        // ---- dispatch_io and dispatch_read/write
        //
        // Read and written at the call, and the handler queued with what came
        // of it. A handler may be called any number of times so long as the
        // last says done, and once with everything is a number the API allows.
        // A socket or a pipe is read for what is there now rather than to its
        // end, which would wait on a peer while holding the guest's turn.
        auto readAll = [&](int fd, bool at_offset, uint64_t offset, uint32_t length,
                           int* error) -> uint32_t {
            *error = 0;
            if (!libc_.guestOwnsFd(fd)) {
                *error = EBADF;
                return data_empty_ ? data_empty_ : makeDispatchData(0, 0);
            }
            struct stat st {};
            const bool stream = fstat(fd, &st) == 0 && !S_ISREG(st.st_mode);
            std::vector<uint8_t> got;
            uint8_t chunk[65536];
            uint64_t pos = offset;
            while (got.size() < length) {
                const size_t want = std::min<size_t>(sizeof chunk, length - got.size());
                ssize_t n;
                if (stream) {
                    int avail = 0;
                    if (ioctl(fd, FIONREAD, &avail) != 0 || avail <= 0) break;
                    n = ::read(fd, chunk, std::min<size_t>(want, static_cast<size_t>(avail)));
                } else {
                    n = at_offset ? ::pread(fd, chunk, want, static_cast<off_t>(pos))
                                  : ::read(fd, chunk, want);
                }
                if (n < 0) {
                    if (errno == EINTR) continue;
                    *error = errno;
                    break;
                }
                if (n == 0) break;
                got.insert(got.end(), chunk, chunk + n);
                pos += static_cast<uint64_t>(n);
            }
            if (got.empty()) return data_empty_ ? data_empty_ : makeDispatchData(0, 0);
            const uint32_t at = libc_.heap().alloc(static_cast<uint32_t>(got.size()));
            if (!at) {
                *error = ENOMEM;
                return data_empty_ ? data_empty_ : makeDispatchData(0, 0);
            }
            memcpy(memory_.host(at), got.data(), got.size());
            return makeDispatchData(at, static_cast<uint32_t>(got.size()));
        };
        auto writeAll = [&](int fd, bool at_offset, uint64_t offset, uint32_t data) -> int {
            if (!libc_.guestOwnsFd(fd)) return EBADF;
            const DispatchData* d = dataOf(data);
            if (!d) return EINVAL;
            uint32_t done = 0;
            while (done < d->size) {
                const ssize_t n =
                    at_offset ? ::pwrite(fd, memory_.host(d->addr + done), d->size - done,
                                         static_cast<off_t>(offset + done))
                              : ::write(fd, memory_.host(d->addr + done), d->size - done);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    return errno;
                }
                done += static_cast<uint32_t>(n);
            }
            return 0;
        };
        // A guest handler, copied, called on `queue` with these words after
        // the literal.
        auto queueHandler = [&](uint32_t queue, uint32_t handler,
                                std::initializer_list<uint32_t> words) {
            // Kept for good: the call literal below names it, and is what
            // is freed when it has run.
            const uint32_t copy = retainGuestBlock(handler);
            const uint32_t invoke = invokeOf(copy);
            if (!invoke) return;
            std::vector<uint32_t> all{copy};
            all.insert(all.end(), words.begin(), words.end());
            uint32_t call = 0;
            switch (all.size()) {
                case 1: call = dispatchCall(invoke, {all[0]}); break;
                case 2: call = dispatchCall(invoke, {all[0], all[1]}); break;
                case 3: call = dispatchCall(invoke, {all[0], all[1], all[2]}); break;
                default: call = dispatchCall(invoke, {all[0], all[1], all[2], all[3]}); break;
            }
            if (call) startAsyncBlock(queue ? queue : main_queue_, call);
        };
        auto makeChannel = [&](const DispatchIO& io) -> uint32_t {
            const uint32_t token = allocGuest(4);
            if (!token) return 0;
            memory_.write<uint32_t>(token, 0);
            dispatch_io_[token] = io;
            return token;
        };
        if (sym == "_dispatch_io_create") {
            // (type, fd, queue, cleanup_handler(error))
            DispatchIO io;
            io.type = cpu.r[0];
            io.fd = static_cast<int32_t>(cpu.r[1]);
            io.queue = cpu.r[2];
            if (cpu.r[3]) io.cleanup = retainGuestBlock(cpu.r[3]);
            returnToGuest(interpreter, makeChannel(io));
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_io_create_with_path") {
            // (type, path, oflag, mode, queue, cleanup_handler): the last two
            // on the stack. Opened now; a path that will not open gives a
            // channel whose every handler is told why, as on a device.
            DispatchIO io;
            io.type = cpu.r[0];
            io.queue = memory_.read<uint32_t>(cpu.sp());
            const uint32_t cleanup = memory_.read<uint32_t>(cpu.sp() + 4);
            if (cleanup) io.cleanup = retainGuestBlock(cleanup);
            io.fd = libc_.openForGuest(guestString(cpu.r[1]), static_cast<int32_t>(cpu.r[2]),
                                       static_cast<int32_t>(cpu.r[3]));
            io.error = io.fd < 0 ? errno : 0;
            io.owns_fd = io.fd >= 0;
            returnToGuest(interpreter, makeChannel(io));
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_io_create_with_io") {
            // (type, io, queue, cleanup_handler): the same descriptor, which
            // the first channel still owns.
            auto it = dispatch_io_.find(cpu.r[1]);
            DispatchIO io;
            io.type = cpu.r[0];
            io.fd = it == dispatch_io_.end() ? -1 : it->second.fd;
            io.error = it == dispatch_io_.end() ? EBADF : it->second.error;
            io.queue = cpu.r[2];
            if (cpu.r[3]) io.cleanup = retainGuestBlock(cpu.r[3]);
            returnToGuest(interpreter, makeChannel(io));
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_io_read" || sym == "_dispatch_io_write") {
            // (channel, offset, length or data, queue, handler(done, data,
            // error)): the offset is r1:r2, so the queue and the handler are
            // the stack's first two words.
            auto it = dispatch_io_.find(cpu.r[0]);
            const uint64_t offset =
                static_cast<uint64_t>(cpu.r[1]) | (static_cast<uint64_t>(cpu.r[2]) << 32);
            const uint32_t queue = memory_.read<uint32_t>(cpu.sp());
            const uint32_t handler = memory_.read<uint32_t>(cpu.sp() + 4);
            int error = it == dispatch_io_.end() ? EBADF
                        : it->second.closed       ? ECANCELED
                                                  : it->second.error;
            const bool random = it != dispatch_io_.end() && it->second.type == 1;
            uint32_t data = data_empty_;
            if (!error && sym == "_dispatch_io_read") {
                data = readAll(it->second.fd, random, offset, cpu.r[3], &error);
            } else if (!error) {
                error = writeAll(it->second.fd, random, offset, cpu.r[3]);
                // What could not be written, which is everything or nothing.
                data = error ? cpu.r[3] : 0;
            }
            if (handler) queueHandler(queue, handler, {1u, data, static_cast<uint32_t>(error)});
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_read") {
            // (fd, length, queue, handler(data, error))
            int error = 0;
            const uint32_t data =
                readAll(static_cast<int32_t>(cpu.r[0]), false, 0, cpu.r[1], &error);
            if (cpu.r[3]) queueHandler(cpu.r[2], cpu.r[3], {data, static_cast<uint32_t>(error)});
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_write") {
            // (fd, data, queue, handler(data, error)): the data handed back is
            // what was not written.
            const int error = writeAll(static_cast<int32_t>(cpu.r[0]), false, 0, cpu.r[1]);
            if (cpu.r[3])
                queueHandler(cpu.r[2], cpu.r[3],
                             {error ? cpu.r[1] : 0u, static_cast<uint32_t>(error)});
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_io_close") {
            // (channel, flags). The cleanup handler is the channel's last word,
            // with the error its path left, if any.
            auto it = dispatch_io_.find(cpu.r[0]);
            if (it != dispatch_io_.end() && !it->second.closed) {
                DispatchIO& io = it->second;
                io.closed = true;
                if (io.owns_fd) libc_.closeForGuest(io.fd);
                if (io.cleanup) {
                    if (const uint32_t invoke = invokeOf(io.cleanup)) {
                        if (const uint32_t call = dispatchCall(
                                invoke, {io.cleanup, static_cast<uint32_t>(io.error)}))
                            startAsyncBlock(io.queue ? io.queue : main_queue_, call);
                    }
                }
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // How often and in what sizes a long read is handed over in pieces,
        // and every read here is handed over whole.
        if (sym == "_dispatch_io_set_interval" || sym == "_dispatch_io_set_high_water" ||
            sym == "_dispatch_io_set_low_water") {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }

        // ---- dispatch sources: timers, and the three data types
        //
        // A source is a handle the guest holds, made the way a queue token and
        // a semaphore handle are made: a small guest allocation, because the
        // guest stores it in an ivar, compares it against null and hands it
        // back, and an address of this side's choosing is the one shape of
        // value it can never confuse with something of its own.
        //
        // A timer fires onto the guest's own FIFO -- see pumpDispatchSources.
        // That is the only place it can fire: the event handler is a guest
        // block, guest code runs inside the turn and the bridge's section, and
        // a host dispatch_source_t would call it from a thread of libdispatch's
        // choosing with nothing on the guest side locked. It is also all a
        // timer needs, because the FIFO already carries a due time for
        // dispatch_after and a timer is a dispatch_after that puts itself
        // back.
        //
        // The rest are what a guest merges into its own (DATA_ADD, DATA_OR,
        // DATA_REPLACE: dispatch_source_merge_data), a descriptor that can be
        // read or written, which is how a socket library waits on its socket,
        // and what the kernel tells: see kernel_sources.mm. The handle of one
        // that watches a descriptor is the guest's own, which is the host's
        // number.
        if (sym == "_dispatch_source_create") {
            // (type, handle, mask, queue). The type is the address of one of
            // the _dispatch_source_type_s variables; see bindDataSymbols.
            const uint32_t type = cpu.r[0], queue = cpu.r[3];
            uint32_t handle = cpu.r[1], mask = cpu.r[2];
            // What each may be asked, and what it is made of. A mask with any
            // other bit, or a handle where there is nothing to name, is
            // answered with no source at all, as an iPhone 5 on iOS 9 answered
            // (fw.source.made.*). A descriptor or a process is not looked at
            // before the source is resumed.
            using Kind = DispatchSource::Kind;
            static const struct {
                const char* spelling;
                Kind kind;
                uint32_t mask;
                bool named;  // the handle says what is watched
            } kMade[] = {
                {"DISPATCH_SOURCE_TYPE_TIMER", Kind::Timer, 0x7, false},
                {"DISPATCH_SOURCE_TYPE_DATA_ADD", Kind::DataAdd, 0, false},
                {"DISPATCH_SOURCE_TYPE_DATA_OR", Kind::DataOr, 0, false},
                {"DISPATCH_SOURCE_TYPE_DATA_REPLACE", Kind::DataReplace, 0, false},
                {"DISPATCH_SOURCE_TYPE_READ", Kind::Read, 0, true},
                {"DISPATCH_SOURCE_TYPE_WRITE", Kind::Write, 0, true},
                {"DISPATCH_SOURCE_TYPE_VNODE", Kind::Vnode, 0x7f, true},
                {"DISPATCH_SOURCE_TYPE_PROC", Kind::Proc, 0xe8000000u, true},
                {"DISPATCH_SOURCE_TYPE_SIGNAL", Kind::Signal, 0, true},
                {"DISPATCH_SOURCE_TYPE_MEMORYPRESSURE", Kind::Memory, 0x7, false},
                {"DISPATCH_SOURCE_TYPE_MACH_SEND", Kind::MachSend, 0x1, true},
                {"DISPATCH_SOURCE_TYPE_MACH_RECV", Kind::MachRecv, 0, true},
            };
            auto named_type = source_types_.find(type);
            const std::string spelled =
                named_type != source_types_.end() ? named_type->second
                : source_type_timer_ && type == source_type_timer_ ? "DISPATCH_SOURCE_TYPE_TIMER"
                                                                   : "";
            const auto made = std::find_if(std::begin(kMade), std::end(kMade),
                                           [&](const auto& m) { return spelled == m.spelling; });
            if (made == std::end(kMade)) {
                r.error = "dispatch_source_create: a source type this side never bound";
                return r;
            }
            const Kind kind = made->kind;
            if ((mask & ~made->mask) || (!made->named && handle) ||
                (kind == Kind::Signal && handle >= 32)) {
                NSLog(@"ios32: dispatch_source_create: no %s source has handle %#x and mask %#x",
                      made->spelling, handle, mask);
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            // What libdispatch puts there itself.
            if (kind == Kind::MachSend) mask = 0x1;
            if (kind == Kind::MachRecv) mask = 0x2;
            if (kind == Kind::DataAdd || kind == Kind::DataOr || kind == Kind::DataReplace)
                mask = 0xffffffffu;
            const uint32_t token = allocGuest(4);
            if (!token) {
                r.error = "dispatch_source_create: no guest memory for the handle";
                return r;
            }
            memory_.write<uint32_t>(token, 0);
            DispatchSource s;
            // A null queue means the default one, which on a device is a
            // global queue and here is the main FIFO, so a handler runs on
            // the main thread rather than a thread of its own -- where a
            // guest's own callbacks are already put back, and as it was
            // when every guest thread took turns on one context.
            s.queue = queue ? queue : main_queue_;
            s.kind = kind;
            s.handle = handle;
            s.mask = mask;
            dispatch_sources_[token] = s;
            // Born suspended, and this is the line that says so. The API's own
            // contract is that dispatch_source_create hands back a source that
            // delivers nothing until the caller has set its handlers and
            // called dispatch_resume -- so the suspend count starts at one,
            // and the guest's own resume is what brings it to zero. All five
            // apps that create a source import dispatch_resume. Kept in
            // queue_suspends_ rather than in a flag of the source's own,
            // because _dispatch_suspend and _dispatch_resume already count
            // exactly this and a source is one of the things they are called
            // on.
            queue_suspends_[token] = 1;
            NSLog(@"ios32: dispatch %s source %#x on queue %#x",
                  kind == Kind::Timer ? "timer" : s.fedByTheKernel() ? made->spelling : "data",
                  token, s.queue);
            returnToGuest(interpreter, token);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_source_set_event_handler" ||
            sym == "_dispatch_source_set_cancel_handler") {
            auto it = dispatch_sources_.find(cpu.r[0]);
            if (it == dispatch_sources_.end()) {
                // Not a handle this side made. Answering 0 and going on would
                // leave the guest with a source it believes has a handler, so
                // this says which call was made against what instead.
                r.error = std::string(sym.c_str()) + ": " +
                          "the first argument is not a source this side made";
                return r;
            }
            // Copied, for the reason dispatch_async's block is: the literal
            // was built in a frame that is about to go, and a handler outlives
            // the call that sets it by definition. Held by the source for
            // good: a firing may still be queued when the handler is
            // replaced, and nothing here knows when the source itself goes.
            const uint32_t copy = retainGuestBlock(cpu.r[1]);
            if (sym == "_dispatch_source_set_event_handler") {
                it->second.handler = copy;
            } else {
                it->second.cancel_handler = copy;
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // The function form: (source, function), the function taking the
        // source's context. It becomes the same thing the block form stores
        // -- a literal on the source, queued by the pump on the source's queue
        // and run there as guest code -- so everything that fires, coalesces
        // and suspends a handler does so for this one without knowing which
        // it has. The literal is a call of this side's making, kept for as
        // long as the session: one that was replaced may still be on a queue,
        // and forty bytes is what not asking costs. A null function takes the
        // handler away, as it does on a device.
        if (sym == "_dispatch_source_set_event_handler_f") {
            auto it = dispatch_sources_.find(cpu.r[0]);
            if (it == dispatch_sources_.end()) {
                r.error = "dispatch_source_set_event_handler_f: the first argument is "
                          "not a source this side made";
                return r;
            }
            uint32_t call = 0;
            if (cpu.r[1]) {
                call = dispatchCall(cpu.r[1], {});
                if (!call) {
                    r.error = "dispatch_source_set_event_handler_f: no guest memory "
                              "for the handler";
                    return r;
                }
                dispatch_calls_.erase(call);
                dispatch_source_calls_[call] = cpu.r[0];
            }
            it->second.handler = call;
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_source_set_timer") {
            // (source, start, interval, leeway): one pointer and three 64-bit
            // values, which is the one call in this family whose arguments do
            // not all fit in the registers. iOS aligns a 64-bit type to four
            // bytes rather than eight, so nothing is rounded up to an even
            // register and the interval is *split* -- its low half in r3 and
            // its high half in the first stack word. time64 above cannot say
            // that, because it only ever reads registers.
            //
            // Read off a guest that arms a one-second repeating timer with half
            // a second of leeway:
            //
            //     blx _dispatch_time      ; the deadline, in r0:r1
            //     mov r2, r0 / mov r6, r1
            //     movw r0, #0x6500 / movt r0, #0x1dcd   ; 500000000
            //     movw r3, #0xca00 / movt r3, #0x3b9a   ; 1000000000
            //     str.w r8, [sp]        ; r8 is 0 -- the interval's high half
            //     str r0, [sp, #4]      ; the leeway's low half
            //     str.w r8, [sp, #8]    ; the leeway's high half
            //     mov r1, r2 / mov r2, r6   ; the deadline into r1:r2
            //     mov r0, sl                ; the source
            //     blx _dispatch_source_set_timer
            //
            // -- the deadline in r1:r2 with r1 not skipped, the interval
            // across r3 and [sp], the leeway wholly on the stack. Under
            // generic AAPCS every one of those would sit a register or a word
            // further along.
            //
            // The rule below is Args::next64's, in core/src/bridge/libc_bridge.mm,
            // and not a second one: take words in order from r0..r3 and then
            // from the stack, and a 64-bit value is two of them. It is spelled
            // out here only because Args is local to that file.
            uint32_t core = 0, stack_off = 0;
            auto word = [&]() -> uint32_t {
                if (core < 4) return cpu.r[core++];
                uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
                stack_off += 4;
                return v;
            };
            auto next64 = [&]() -> uint64_t {
                uint64_t lo = word();
                return lo | (static_cast<uint64_t>(word()) << 32);
            };
            const uint32_t token = word();
            const uint64_t start = next64();
            const uint64_t interval = next64();
            next64();  // leeway: how late a firing may be, which is nothing
                       // this can promise -- the pump's own cadence is two
                       // milliseconds and the FIFO's depth decides the rest.
            auto it = dispatch_sources_.find(token);
            if (it == dispatch_sources_.end()) {
                r.error = "dispatch_source_set_timer: the first argument is not a "
                          "source this side made";
                return r;
            }
            DispatchSource& s = it->second;
            const double now = dispatchNow() / 1e9;
            // DISPATCH_TIME_FOREVER as the start is how a guest disarms a
            // timer it does not want to cancel: nothing is ever due.
            if (start == kTimeForever) {
                s.armed = false;
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            s.next_fire = start == kTimeNow ? now : start / 1e9;
            if (s.next_fire < now) s.next_fire = now;
            // DISPATCH_TIME_FOREVER as the interval is the documented way to
            // say "once", and so is an interval of zero in practice: every
            // caller that means a repeating timer passes a real period.
            s.interval = (interval == 0 || interval == kTimeForever)
                             ? 0.0
                             : interval / 1e9;
            s.armed = true;
            NSLog(@"ios32: timer source %#x fires in %.3f s, every %.3f s", token,
                  s.next_fire - now, s.interval);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_source_cancel") {
            auto it = dispatch_sources_.find(cpu.r[0]);
            if (it != dispatch_sources_.end() && !it->second.cancelled) {
                DispatchSource& s = it->second;
                s.cancelled = true;
                s.armed = false;
                s.watch.reset();
                // The cancel handler runs asynchronously on the source's own
                // queue after the source has stopped, which is what the real
                // one promises and what its callers rely on: it is where a
                // guest closes the file, releases the source and lets go of
                // whatever the timer was driving. Queued rather than called,
                // so that a cancel from inside the event handler does not run
                // the cancel handler inside it too. And not while the source
                // is suspended, a source never resumed among them: libdispatch
                // runs the cancel handler from the source's own invocation,
                // which a suspended source does not have, so it waits for
                // the resume (pumpDispatchSources).
                if (queueSuspended(cpu.r[0])) s.cancel_owed = s.cancel_handler != 0;
                else if (s.cancel_handler) startAsyncBlock(s.queue, s.cancel_handler);
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // ---- dispatch semaphores
        //
        // A count on this side and a guest cell for the handle, which is the
        // shape the Mach and POSIX semaphores already have -- and answered
        // here beside them for the same reason: a wait that finds nothing to
        // take has to park the thread, and only this side knows which thread
        // is running.
        //
        // The handle is a guest cell rather than a small port number because
        // this one is a *pointer* to the guest: it stores it in an ivar, tests
        // it against null and hands it back, and an address of ours is the one
        // shape of value it can never confuse with something of its own.
        if (sym == "_dispatch_semaphore_create") {
            const int32_t value = static_cast<int32_t>(cpu.r[0]);
            uint32_t token = 0;
            // A negative count is NULL from the real one, and callers test for
            // it. Nothing else here refuses, so refusing when asked to is the
            // whole of the contract.
            if (value >= 0 && (token = allocGuest(4)) != 0) {
                memory_.write<uint32_t>(token, 0);
                libc_.semaphoreCreateAt(token, value);
                NSLog(@"ios32: dispatch semaphore %#x (%d)", token, value);
            }
            returnToGuest(interpreter, token);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_semaphore_signal") {
            const uint32_t sem = cpu.r[0];
            if (libc_.semaphoreKnown(sem)) {
                noteGuestWakes(sem);
                libc_.semaphorePost(sem);
                guestSemaphorePosted();
            }
            // Non-zero means "a thread was woken and you may want to call out
            // to it". A parked guest thread is told of the post and re-tests
            // its own trap, and nothing is asked of the caller for that -- so
            // the honest answer is the one that asks the caller to do nothing.
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_semaphore_wait") {
            constexpr uint32_t kTimedOut = 49;  // KERN_OPERATION_TIMED_OUT
            const uint32_t sem = cpu.r[0];
            const uint64_t when = time64(1);
            if (!libc_.semaphoreKnown(sem)) {
                // A handle this side never made. Succeeding is the answer that
                // leaves the guest where it was going: the alternative is a
                // permanent timeout on a semaphore it believes it created.
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            if (libc_.semaphoreTake(sem)) {
                if (current_thread_ && current_thread_->wait_sem == sem) {
                    current_thread_->wait_sem = 0;
                    current_thread_->wait_deadline = 0.0;
                }
                returnToGuest(interpreter, 0);
                r.handled = true;
                return r;
            }
            if (when == kTimeNow) {
                returnToGuest(interpreter, kTimedOut);
                r.handled = true;
                return r;
            }
            const double deadline = when == kTimeForever ? 0.0 : when / 1e9;
            auto now = [] {
                struct timeval tv;
                gettimeofday(&tv, nullptr);
                return tv.tv_sec + tv.tv_usec / 1e6;
            };
            if (GuestThread* t = current_thread_) {
                // Left on the trap, as the Mach and POSIX waits are: the wait
                // is all this thread does with every slice it is given until
                // the count moves. Set once, so re-entering does not push the
                // deadline of a timed wait forward each time it is re-tested.
                if (t->wait_sem != sem) {
                    t->wait_sem = sem;
                    t->wait_deadline = deadline;
                }
                if (t->wait_deadline != 0.0 && now() >= t->wait_deadline) {
                    t->wait_sem = 0;
                    t->wait_deadline = 0.0;
                    returnToGuest(interpreter, kTimedOut);
                } else {
                    t->park_sem = sem;
                    t->park_sem_posts = libc_.semaphorePostsNear(sem);
                    libc_.requestYield();
                    if (interpreter.inCompiled()) {
                        ++spurious_wakes_;
                        interpreter.requestParkUnwind();
                    }
                }
                r.handled = true;
                return r;
            }
            const bool got = waitOnMain(interpreter, "dispatch semaphore", sem, deadline,
                                        [&] { return libc_.semaphoreTake(sem); });
            if (!got && deadline != 0.0) {
                returnToGuest(interpreter, kTimedOut);
                r.handled = true;
                return r;
            }
            // A wait with no deadline that was given up. The guest walks into
            // its critical section on the next instruction whatever this
            // answers -- pop'n ignores the return of every one of these --
            // and signals on the way out, so the count is charged here to
            // keep that signal from becoming a spare one. See
            // LibcBridge::semaphoreCharge.
            if (!got) libc_.semaphoreCharge(sem);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // Suspending a queue really does hold its blocks back, because that is
        // the only thing the call is for: RewardNetwork suspends its own queue
        // to stop a request chain it has already answered, and a no-op would
        // run the rest of that chain against a server that answered 500.
        // Counted rather than flagged -- dispatch_suspend nests, and only the
        // resume that brings the count back to zero starts the queue again.
        // A block already running goes on to its end; what is held is every
        // block the queue, or a queue aimed at it, has not started
        // (queueSuspended), and the resume puts them out (queueResumed).
        if (sym == "_dispatch_suspend" || sym == "_dispatch_resume") {
            const uint32_t q = cpu.r[0];
            // Neither the main queue nor a global one: libdispatch returns
            // from both calls at once for its global objects, so a block
            // given to the main queue after a dispatch_suspend of it runs as
            // if nothing had been said -- this Mac's libdispatch, asked, runs
            // it at the next turn of the main run loop, and a global queue's
            // at once.
            if (q && q != main_queue_ && !isGlobalQueue(q)) {
                uint32_t& depth = queue_suspends_[q];
                if (sym == "_dispatch_suspend") {
                    ++depth;
                } else if (depth) {
                    if (--depth == 0) {
                        installSourceNamed(q);
                        queueResumed();
                    }
                } else {
                    // A resume with nothing to resume. libdispatch ends the
                    // process here ("BUG IN CLIENT OF LIBDISPATCH: Over-resume
                    // of an object"), so no app that ran on a device makes
                    // one, and one seen here is likelier to be a count this
                    // side kept wrong than the guest's: said, and the count
                    // left at nothing.
                    static uint32_t said = 0;
                    if (++said <= 8) {
                        NSLog(@"ios32: dispatch_resume of %#x, which is not suspended; "
                              @"libdispatch would end the process for an over-resume, "
                              @"and here it is ignored",
                              q);
                    }
                }
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        // Retain counting a queue would be bookkeeping with nothing behind it:
        // the FIFO is this bridge's and outlives every reference the guest
        // holds -- and so does a semaphore's count, for the same reason. A
        // target queue decides which thread work runs on, and there is one.
        // A target queue decides which thread work runs on, and now that
        // queues have threads that is a question with an answer: recorded,
        // and read by targetsMainQueue. Null means the default target.
        if (sym == "_dispatch_set_target_queue") {
            const uint32_t q = cpu.r[0], target = cpu.r[1];
            if (q && target && target != q) queue_targets_[q] = target;
            else if (q) queue_targets_.erase(q);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_dispatch_release" || sym == "_dispatch_retain" ||
            // Deprecated since iOS 6 and a log line on the device, of the
            // object's description; there is no description of a queue here
            // worth printing, so the line is not printed. A guest can call it
            // at launch, and unbridged that stopped the thread.
            sym == "_dispatch_debug") {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
    }
    // A function-local static's guard: the same gate as dispatch_once's, in
    // three calls. The guest tests the guard inline and calls acquire only
    // while release has not yet set it; acquire answers 1 to the one caller
    // that is to run the initialiser and 0 once it has, and abort, which a
    // throw out of the initialiser calls, clears the guard for the next
    // caller to try.
    //
    // It used to answer 1 to every caller while the guard was clear, so two
    // threads both ran a static's initialiser -- the second over the first's
    // half-made object, or the first going on with an object the second was
    // making again. It was written when the guest's threads took turns on one
    // context. Now the first caller is written down as its runner, and every
    // other waits as at dispatch_once until release or abort strikes it out:
    // after a release it finds the guard set and answers 0, after an abort it
    // becomes the runner itself. The runner asking again -- an initialiser
    // that reaches its own static, which on a device aborts the process -- is
    // answered 1 as it always was rather than waiting for itself. Nothing is
    // written into the guard while it runs; the record is this side's.
    if (sym.compare(0, 13, "___cxa_guard_") == 0) {
        const uint32_t guard = cpu.r[0];
        const bool mapped =
            guard && memory_.regionEnd(guard) >= static_cast<uint64_t>(guard) + 4;
        auto strike_out = [&] {
            std::lock_guard<std::mutex> held(once_mutex_);
            once_runners_.erase(guard);
        };
        if (sym == "___cxa_guard_release" || sym == "___cxa_guard_abort") {
            if (mapped) {
                if (sym == "___cxa_guard_release") memory_.write<uint8_t>(guard, 1);
                else memory_.write<uint32_t>(guard, 0);
            }
            strike_out();
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "___cxa_guard_acquire") {
            auto running = [&] {
                std::lock_guard<std::mutex> held(once_mutex_);
                return once_runners_.count(guard) != 0;
            };
            uint32_t answer = 1;
            for (;;) {
                if (!mapped) break;
                if (memory_.read<uint8_t>(guard)) {
                    answer = 0;
                    break;
                }
                const OnceWait waited =
                    waitForOnceRunner(interpreter, guard, "a static's initialiser", running);
                if (waited == OnceWait::Again) {
                    r.handled = true;
                    return r;
                }
                if (waited == OnceWait::Mine) break;
                if (waited == OnceWait::Waited) {
                    // Released, aborted, or still running when the main
                    // context stopped waiting for it, which then goes on as
                    // dispatch_once's does: with what it has.
                    if (running()) {
                        answer = 0;
                        break;
                    }
                    continue;
                }
                std::lock_guard<std::mutex> held(once_mutex_);
                once_runners_[guard] = (const void*)current_thread_;
                break;
            }
            returnToGuest(interpreter, answer);
            r.handled = true;
            return r;
        }
    }
    }  // and on into case 75
