// Part of core/src/bridge/objc_bridge.mm: imports answered without the bridge's lock: guest mutexes, the unlocked table, and dispatchSection().
// An uncontended guest mutex, answered with no bridge section, no table lock
// and no lookup that is not a compare-and-swap.
//
// A guest's screen transition is what this is for: four million bridge
// calls can come inside one guest call, most of them these two symbols, with the other
// guest threads parked on _pthread_cond_wait and _semaphore_wait -- so not one
// of those four million is contended. Priced with
// `m32run --bench-import _pthread_mutex_lock:200000`: 197 ns a call before
// any of this, 56 ns once the block stopped sitting behind a hundred and
// ninety symbol comparisons, and 25 ns once it stopped taking two locks to
// answer a question nobody was asking.
//
// What it may *not* do is decide anything a waiter could be wrong about. So
// it answers exactly three shapes and declines everything else:
//
//   - an acquire that finds the mutex free, or already this context's;
//   - a trylock, which is the same test with a different refusal;
//   - a release by the context that holds it.
//
// A mutex it has never seen has no slot and is declined, so the first acquire
// of every guest mutex goes the long way and makes one. A contended acquire
// is declined and waits exactly where it waited before. init and destroy are
// declined: they move somebody else's ownership and they are rare.
bool ObjCBridge::fastGuestMutex(Interpreter& interpreter, uint32_t import_index,
                                BridgeResult& r) {
    const MutexOp op = mutex_op_[import_index];
    if (op == MutexOp::No) return false;
    // The falsification arm has no fast answer -- the whole point of it is to
    // run the *old* no-op through the same door. See the block in dispatch.
    if (!guest_mutex_real_) return false;
    CpuState& cpu = interpreter.cpu();
    GuestMutex* m = guestMutexFind(cpu.r[0]);
    if (!m) return false;
    const uint32_t self = contextId();
    // The counter the pump and offerGuestTurn read. This context's own, and
    // atomic exactly so that it can be moved from here; see locks_held.
    LockCount& held =
        current_thread_ ? current_thread_->locks_held : main_locks_;

    if (op == MutexOp::Unlock) {
        // Only the owner. A stranger's unlock is tolerated rather than
        // refused (CRI unlocks defensively) but it is the slow path's
        // tolerance, not a second copy of it here.
        if (m->owner.load(std::memory_order_relaxed) != self) return false;
        // Other contexts reading under this hold: the lock goes to one of
        // them rather than free, and only the slow path knows who they are.
        if (m->sharers.load(std::memory_order_relaxed)) return false;
        const uint32_t d = m->depth.load(std::memory_order_relaxed);
        // Owed render callbacks are run by the slow path, which can.
        if (d <= 1 && !current_thread_ &&
            audio_at_unlock_.load(std::memory_order_relaxed) &&
            held.load(std::memory_order_relaxed) <= 1)
            return false;
        if (d > 1) {
            // The same section left, not the last one. Nobody can be waiting
            // on a mutex that is still held, so there is nothing to tell.
            m->depth.store(d - 1, std::memory_order_relaxed);
        } else {
            m->depth.store(0, std::memory_order_relaxed);
            uint32_t mine = self;
            if (!m->owner.compare_exchange_strong(mine, 0,
                                                  std::memory_order_seq_cst,
                                                  std::memory_order_relaxed)) {
                // A takeover moved it while we were letting go. Declined, so
                // that the slow path answers -- it is the only place that
                // knows what a takeover means. The depth cleared above is the
                // taker's now, and that is the lesser of the two evils on
                // offer: clearing it after the swap instead would let a
                // *legitimate* next owner have its own depth cleared under
                // it, which is a lock that never unlocks. A takeover is
                // already two contexts inside one section (see branch 3) and
                // this is a lost recursion level inside that.
                return false;
            }
            dropHeldCount(held);
            ++lock_moves_[kLockFastDrop];
            if (callback_probe_) noteBorrowedDrop(cpu.r[0]);
            guestMutexFreed();
        }
    } else {
        const uint32_t depth = takeGuestMutexSlot(*m, self);
        if (!depth) {
            // Somebody else's. Every way of waiting for it -- and the trylock
            // that refuses to -- is back on the slow path, with the section
            // taken where it always was.
            return false;
        }
        if (callback_probe_) noteBorrowedTake(cpu.r[0], depth);
        if (depth == 1) {
            held.fetch_add(1, std::memory_order_relaxed);
            ++lock_moves_[kLockFastTake];
            m->reading.store(op == MutexOp::ReadLock || op == MutexOp::ReadTry,
                             std::memory_order_relaxed);
        }
    }
    // IOS32_SYMHIST counts what the guest asked for and not what the bridge
    // found cheap, so this path is counted like every other. Same line as
    // dispatchUnlocked's.
    if (counting_traps_.load(std::memory_order_relaxed))
        sym_hits_[import_index].fetch_add(1, std::memory_order_relaxed);
    returnToGuest(interpreter, 0);
    r.handled = true;
    return true;
}

// pthread_self, pthread_getspecific, pthread_setspecific and ___error, as
// the interpreter's loop asks them without a stop (Interpreter::fastImport).
//
// Each answer reads what only this bridge knows, so its one body is here and
// not the library's: the identity contextId gives, and LibcBridge's
// getSpecific, setSpecific and errnoAddress, which the arms call too. Asked
// from the loop, with no section held, each declines what the section is for:
// a key past the context's TSD array or a context with none (the map behind
// them is the section's), and an errno cell not made yet (the heap is the
// arm's to take it from). And every one of them declines while an exception
// a nested run raised is waiting to land: returnToGuest lands it at the next
// return to the guest, which is the stop's to make. IOS32_TSDWATCH is in the
// bodies, and says what it said.
bool ObjCBridge::answerInLoop(void* bridge, FastImport op, CpuState& cpu) {
    ObjCBridge& b = *static_cast<ObjCBridge*>(bridge);
    if (b.libc_.hasPendingUnwind()) return false;
    uint32_t value = 0;
    switch (op) {
    case FastImport::PthreadSelf:
        value = b.contextId();
        break;
    case FastImport::GetSpecific:
        if (!b.libc_.getSpecific(b, b.memory_, cpu.r[0], cpu.lr(), false, &value)) return false;
        break;
    case FastImport::SetSpecific:
        if (!b.libc_.setSpecific(b, b.memory_, cpu.r[0], cpu.r[1], cpu.lr(), false)) return false;
        break;
    case FastImport::Errno:
        value = b.libc_.errnoAddress(b.memory_, false);
        if (!value) return false;
        break;
    default:
        return false;
    }
    cpu.r[0] = value;
    return true;
}

bool ObjCBridge::dispatchUnlocked(Interpreter& interpreter, uint32_t import_index,
                                  BridgeResult& r) {
    const Unlocked how = unlocked_[import_index];
    if (how == Unlocked::No) return false;
    // pthread_mach_thread_np of a thread that is not the caller: whose slot
    // that is is in threads_, which the section guards.
    if (how == Unlocked::SelfPort && interpreter.cpu().r[0] != contextId()) return false;
    if (counting_traps_.load(std::memory_order_relaxed))
        sym_hits_[import_index].fetch_add(1, std::memory_order_relaxed);
    if (how == Unlocked::Self || how == Unlocked::SelfPort) {
        returnToGuest(interpreter, how == Unlocked::Self ? contextId() : machThreadSelf());
        r.handled = true;
        return true;
    }
    // The SjLj chain, which is one guest word read or written and a member
    // under a lock of its own. Answered here rather than through
    // LibcBridge::call because that chain is the other half of what these
    // cost: they sit seven thousand lines into it and a C++ guest makes one
    // pair per function with a try block. A Unity guest's Mono class walk
    // made a hundred and twelve million of them inside a single
    // -[UnityAppController repaintDisplayLink], at 1.46 us each -- a hundred
    // and sixty-nine seconds of a loading screen, measured off the log's own
    // timestamps.
    //
    // Most of them do not get this far any more: the interpreter answers them
    // inside its own loop and never stops (see Interpreter::fastImport). What
    // still arrives here is the first trap of every interpreter, every
    // kFastTrapRun-th one after that, and every trap from an engine that is not
    // the interpreter loop -- compiled code's ios32_dispatch, and the harness.
    // Which is exactly why the work below is a call into the same body that
    // side calls, over the same thread_local chain: two implementations of a
    // list that every @try and every throw unwinds through is the failure this
    // whole change could cause, and the last one anybody would guess at.
    if (how == Unlocked::SjljPush || how == Unlocked::SjljPop) {
        CpuState& cpu = interpreter.cpu();
        libc_.sjljOp(memory_, cpu.r[0], how == Unlocked::SjljPush);
        // The return is the plain one the Libc branch below makes -- pc from
        // lr and nothing else touched. Not returnToGuest, which would also
        // write r0: both calls are void, so a caller may not read it, but the
        // slow path leaves it alone and a shim that behaves one way on most
        // traps and another on every kDispatchPump-th is a bug nobody could
        // reproduce.
        cpu.pc() = cpu.lr() & ~1u;
        r.handled = true;
        return true;
    }
    // Straight to libc, past route_ -- which is a shared vector this path may
    // not write, and which would have answered Route::Libc anyway. The chain
    // inside LibcBridge::call is the same one the locked path walks; what is
    // skipped is the eighty questions the other bridges ask first.
    CpuState& cpu = interpreter.cpu();
    const uint32_t lr = cpu.lr();
    std::string err;
    if (libc_.call(loader_.imports()[import_index].symbol, interpreter, *this, &err,
                   libcEntry(import_index))) {
        cpu.pc() = lr & ~1u;
        r.handled = true;
    } else {
        // A shim on this list can only decline by refusing a guest pointer --
        // strcpy into a destination with no room, calloc past the end of the
        // window -- and it refuses before writing anything, or partway where a
        // page will not take the write and the access faulted. Reported rather
        // than retried under the lock: the answer would be the same failure.
        // None of them sets a resume address or asks for a yield, which is why
        // the locked path's two takes are not repeated here; longjmp is the
        // only shim that sets the first and no shim at all sets the second.
        r.error = err.empty() ? "unlocked shim declined" : err;
    }
    return true;
}

// A guest thread ended where it stands, for the two calls that do not return.
//
// _pthread_exit is one; +[NSThread exit] is the same call by another name, and
// a guest may finish a thread's body with it. There is no return address
// to honour and the frames between here and the start routine are the guest's
// to abandon, so the pc goes to the address that routine's own `bx lr` would
// have reached: the thread stops with StopReason::Returned and the pump retires
// it exactly as it retires one that ran off its own end.
//
// Anything less leaves the thread runnable, and a thread re-entered after its
// exit runs code it has already left. Anything *more* -- ending the host thread
// where it stands, which is what the real call does -- strands the guest turn
// and the bridge's recursive mutex, and a mutex whose owner has gone cannot be
// unlocked by anyone: every context afterwards blocks re-acquiring it inside
// takeGuestTurn, with nothing left running the guest to end the wait.
void ObjCBridge::endGuestThreadHere(uint32_t value) {
    Interpreter* root = current_thread_ ? current_thread_->interpreter.get() : nullptr;
    if (root) {
        // The thread's own interpreter, which is not always this one: an exit
        // reached from inside a native -> guest callback is running on the
        // interpreter callGuest made, and ending that alone would leave the
        // thread to carry on past the call. r0 travels with the pc because the
        // pump reads the exit value back out of it.
        root->cpu().r[0] = value;
        root->cpu().pc() = kReturnSentinel;
        NSLog(@"ios32: guest thread %zu exited with %#x",
              static_cast<size_t>(current_thread_ - threads_.data()), value);
    } else {
        // The main context, which is where Mono's unhandled-exception handler
        // reaches this. Ending the process is what the real call does and is
        // not available -- the process is the launcher's, and this guest is one
        // session inside it -- so the guest gets the half of it that needs no
        // process to end: the call it is in stops here and returns to whatever
        // native caller made it. Its worker threads keep their turns, because a
        // main thread that exits does not take them with it either.
        static uint64_t main_exits = 0;
        if (++main_exits <= 20) {
            NSLog(@"ios32: guest exited its main thread with %#x; the call it "
                  @"was in ends here", value);
        }
    }
}

BridgeResult ObjCBridge::exitGuestThread(Interpreter& interpreter, uint32_t value) {
    endGuestThreadHere(value);
    forgetCxxSteps(&interpreter);
    // A callback that ends this way still has to answer its native caller,
    // and the exit value is not an answer to what it was asked -- a
    // selector returning an object would be handing UIKit that pointer.
    // Nothing, which is what the failed-callback path gives too.
    Interpreter* root = current_thread_ ? current_thread_->interpreter.get() : nullptr;
    if (&interpreter != root) interpreter.cpu().r[0] = 0;
    interpreter.cpu().pc() = kReturnSentinel;
    BridgeResult r;
    r.handled = true;
    return r;
}

// The guest's own pthread mutexes and rwlocks, taken out of dispatch's chain.
//
// A function of its own so that dispatch can reach it in O(1). It used to sit
// behind a hundred and eighty-four `sym == "..."` comparisons and seven
// `sym.compare`s -- and a guest's screen transition can make four million
// bridge calls inside one guest call, most of them these two symbols, so the
// chain in front of the block was being walked four million times to arrive
// somewhere it always arrives. Nothing about what it does changed in the move.
bool ObjCBridge::dispatchGuestMutex(Interpreter& interpreter, const Sym& sym,
                                    BridgeResult& r) {
    CpuState& cpu = interpreter.cpu();
    // The rwlock family answered as the mutex family, which is the same table
    // and the same three waits, with one difference: a context that asks to
    // read a lock its owner holds for reading is let in beside the owner (see
    // shareGuestRead). Readers share the lock on a device, and a reader may
    // *wait* inside its section for another context that then wants to read
    // the same lock: as a mutex the second reader waited for the first for
    // good. (This was found when the guest's threads took turns on one
    // context, and holds the same with each on a host thread of its own.)
    // The record is recursive, so a reader that takes the same lock twice,
    // which is what libswiftCore's metadata cache does, is answered rather
    // than deadlocked.
    //
    // libswiftCore imports three of these and nothing answered them. A nib
    // that unarchived a UIClassSwapper came back nil from -initWithCoder:,
    // NSKeyedUnarchiver raised "this coder is expecting the replaced object to
    // be returned", and the raise came out through UIKit above this bridge's
    // boundary -- so nothing caught it and the process ended. Twice on the
    // phone, from a symbol that was in no gap list because the census had
    // never asked the app's own libraries what *they* import.
    // The libSystem spin locks, which are this same question under other
    // names. They were answered in libc_bridge by doing nothing -- "taken"
    // without taking anything, so two contexts could be inside one section,
    // the failure this file keeps meeting -- and they could not be fixed
    // there: that runs inside the bridge's own critical section, so a wait
    // spun in it holds the one lock the holder needs in order to reach its own
    // unlock. Here they get the three waits that already exist, which is the
    // whole reason to move them rather than to grow a fourth.
    //
    // Two differences from the pthread family, and only two. A spin lock has
    // no init or destroy, so a word the guest zeroes is simply one this table
    // has not seen. And OSSpinLockTry answers the *opposite* way round: true
    // when it got the lock, where pthread_mutex_trylock answers zero. See
    // `spin_try` at each of the two returns that carry a verdict.
    //
    // Recursion is more forgiving here than the real thing: this table is
    // recursive, so a context that takes the same spin lock twice is answered
    // where hardware would hang it. Forgiving is the safe direction -- the
    // guest that does it has a bug either way, and hanging it teaches nobody.
    const bool spin_lock =
        sym == "_OSSpinLockLock" || sym == "_os_unfair_lock_lock";
    const bool spin_unlock =
        sym == "_OSSpinLockUnlock" || sym == "_os_unfair_lock_unlock";
    const bool spin_try =
        sym == "_OSSpinLockTry" || sym == "_os_unfair_lock_trylock";
    const bool spin = spin_lock || spin_unlock || spin_try;

    // One compare before anything is built.
    //
    // This used to construct `pthread_op` -- a std::string, out of a
    // substring -- for *every* symbol that reached this line, which is every
    // libc symbol the chain above did not answer, and then compare it against
    // nine literals. A guest's screen transition can take four million
    // traps inside one guest call, most of them these two, and the string was
    // built on every one of them and on every trap that merely passed by.
    const char* const pthread_tail =
        sym.compare(0, 16, "_pthread_rwlock_") == 0   ? sym.c_str() + 16
        : sym.compare(0, 15, "_pthread_mutex_") == 0  ? sym.c_str() + 15
                                                      : nullptr;
    const bool rwlock = pthread_tail && pthread_tail == sym.c_str() + 16;
    // Compared as a bare pointer rather than as a string: nothing here needs
    // it to own anything, and the nine names are known.
    auto op_is = [&](const char* what) {
        return pthread_tail && strcmp(pthread_tail, what) == 0;
    };
    if (spin ||
        (pthread_tail &&
         (op_is("lock") || op_is("unlock") || op_is("trylock") ||
          op_is("init") || op_is("destroy") || op_is("rdlock") ||
          op_is("wrlock") || op_is("tryrdlock") || op_is("trywrlock")))) {
        // Which of the three the name really asks for, once the read/write
        // half of it has been set aside.
        const bool taking =
            spin_lock || op_is("lock") || op_is("rdlock") || op_is("wrlock");
        const bool trying = spin_try || op_is("trylock") ||
                            op_is("tryrdlock") || op_is("trywrlock");
        const bool releasing = spin_unlock || op_is("unlock");
        const bool resetting = op_is("init") || op_is("destroy");
        (void)taking;
        // A guest mutex has to actually exclude the other contexts. A no-op
        // lock let the mixer -- running on the main context inside the audio
        // pump -- walk into CRI's ring-buffer critical section whenever the
        // demux worker had been sliced out in the middle of it, and the torn
        // reads decoded as full-scale garbage: measured at half the music
        // squelched to silence.
        //
        // Ownership is by guest *context* and not by host thread; see
        // takeGuestMutex. What differs between the callers below is only how
        // a context that cannot have the mutex *waits* for it: one with a
        // host thread of its own waits (1); the main context waits for a
        // holder on a core of its own (3a) and retries, then takes over,
        // against any other (3), because it must not block for a holder that
        // is not sure to let go.
        //
        // IOS32_GUEST_MUTEX=0 puts the no-op back. That is the falsification
        // arm rather than a compatibility switch: m32run --gmutex runs the
        // same contended section both ways and the no-op arm has to be seen to
        // lose. (It replaces IOS32_COOP_MUTEX, which named a scheme that no
        // longer describes this: the exclusion is not cooperative, only two of
        // the three waits are.)
        // Read once in classifyImports and held in guest_mutex_real_, because
        // the fast path in dispatch has to read the same switch and a
        // function-local static here would not be the same one.
        if (!guest_mutex_real_) {
            // The old no-op, and for a spin lock the old no-op said "you have
            // it": OSSpinLockTry answers true on success.
            returnToGuest(interpreter, spin_try ? 1 : 0);
            r.handled = true;
            return true;
        }
        const uint32_t addr = cpu.r[0];
        const uint32_t self = contextId();
        // The holder's own count of the sections it is inside. A latency hint
        // now rather than a guarantee -- see main_locks_ and pumpThreads.
        LockCount& held =
            current_thread_ ? current_thread_->locks_held : main_locks_;
        // The same, for a context that is not the caller. threadForIdentity
        // answers null for the main context, which is what makes this one
        // expression rather than two cases.
        auto forget = [&](uint32_t owner) {
            if (!owner) return;
            ++lock_moves_[kLockForget];
            if (GuestThread* h = threadForIdentity(owner)) {
                dropHeldCount(h->locks_held);
            } else {
                dropHeldCount(main_locks_);
            }
        };
        if (resetting) {
            // Re-initialising or destroying a mutex somebody still holds is
            // undefined for the guest and happens anyway: a pool that frees a
            // block and mallocs it back runs pthread_mutex_init over an
            // address this table still has an owner for. Emptying the entry
            // under its holder used to leave that holder's counter raised for
            // ever, and a counter that never comes down is a context the
            // scheduler treats as permanently mid-section. Released first,
            // then emptied, then the waiters told -- they will find it free.
            //
            // Emptied rather than erased, now that a lock-free reader may be
            // holding a pointer to the slot: the slot keeps its address for
            // ever and goes back to owner 0, which is what "not in the map"
            // always meant to every reader of it.
            //
            // The depth goes first. A context that takes the mutex the
            // instant this frees it writes depth 1 after its own swap on
            // `owner` succeeds, so clearing the depth afterwards would leave
            // a brand-new holder at depth 0 -- and its own unlock would then
            // never reach zero.
            uint32_t owner = 0;
            std::vector<uint32_t> readers;
            if (GuestMutex* m = guestMutexLookUp(addr)) {
                std::lock_guard<std::mutex> g(mutex_table_);
                m->depth.store(0, std::memory_order_relaxed);
                owner = m->owner.exchange(0, std::memory_order_seq_cst);
                m->taken_over.store(0, std::memory_order_relaxed);
                // And the read holds beside the owner's, each a counter
                // raised like the owner's.
                m->reading.store(0, std::memory_order_relaxed);
                m->sharers.store(0, std::memory_order_relaxed);
                auto it = rw_readers_.find(addr);
                if (it != rw_readers_.end()) {
                    for (const auto& reader : it->second) readers.push_back(reader.first);
                    rw_shared_.fetch_sub(static_cast<uint32_t>(readers.size()),
                                         std::memory_order_relaxed);
                    rw_readers_.erase(it);
                }
            }
            for (uint32_t reader : readers) forget(reader);
            // The type the attributes asked for, which pthread_mutexattr_settype
            // wrote behind Darwin's own attribute signature; see the attribute
            // shims in libc_bridge. No attributes is the normal type.
            if (op_is("init") && !spin) {
                const uint32_t attr = cpu.r[1];
                uint8_t kind = 0;
                if (attr && memory_.isMapped(attr) &&
                    memory_.regionEnd(attr) >= static_cast<uint64_t>(attr) + 8 &&
                    memory_.read<uint32_t>(attr) == kMutexAttrSig)
                    kind = static_cast<uint8_t>(memory_.read<uint32_t>(attr + 4) & 3);
                guestMutexMake(addr)->kind.store(kind, std::memory_order_relaxed);
            }
            if (owner) {
                forget(owner);
                guestMutexFreed();
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return true;
        }
        if (releasing) {
            // A shared read hold, or the owner's last hold passing to a
            // reader still inside; see shareGuestRead.
            if (rwlock && releaseGuestRead(addr, self, held)) {
                returnToGuest(interpreter, 0);
                r.handled = true;
                return true;
            }
            if (dropGuestMutex(addr, self)) {
                dropHeldCount(held);
                ++lock_moves_[kLockSlowDrop];
                if (callback_probe_) noteBorrowedDrop(addr);
                // Owed by an offer that found this context mid-section, and
                // run now that it holds no guest mutex: see offerGuestTurn.
                if (!current_thread_ && !pumping_audio_ && !pumping_ &&
                    held.load(std::memory_order_relaxed) == 0 &&
                    audio_at_unlock_.exchange(false, std::memory_order_relaxed)) {
                    pumpAudioOnce();
                    current_ = &interpreter;
                }
            } else if (!spin_unlock) {
                // Somebody else's, released as libpthread releases a default
                // mutex; see dropGuestMutexHeldElsewhere.
                if (const uint32_t owner = dropGuestMutexHeldElsewhere(addr, self)) {
                    forget(owner);
                    static std::atomic<uint32_t> said{0};
                    if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
                        NSLog(@"ios32: guest mutex %#x unlocked by context %#x, which "
                              @"context %#x held; released, as a default mutex is",
                              addr, self, owner);
                    }
                }
            }
            returnToGuest(interpreter, 0);
            r.handled = true;
            return true;
        }
        // lock / trylock. Depth 1 is a first acquire and is the only one that
        // moves the counter; anything above it is the same section re-entered.
        // Whether this acquire is a read, written into the slot by whichever
        // of the exits below makes this context the owner -- a stale "read"
        // under a writer would let the next reader in beside it.
        const bool reading = op_is("rdlock") || op_is("tryrdlock");
        auto mark_mode = [&] {
            if (!rwlock) return;
            if (GuestMutex* m = guestMutexLookUp(addr))
                m->reading.store(reading, std::memory_order_relaxed);
        };
        if (uint32_t depth = takeGuestMutex(addr, self)) {
            if (depth == 1) {
                held.fetch_add(1, std::memory_order_relaxed);
                ++lock_moves_[kLockSlowTake];
                mark_mode();
            }
            if (callback_probe_) noteBorrowedTake(addr, depth);
            returnToGuest(interpreter, spin_try ? 1 : 0);
            r.handled = true;
            return true;
        }
        // Held by another context for reading, and this one only wants to
        // read too: in beside it. See shareGuestRead.
        if (rwlock && reading) {
            if (uint32_t shares = shareGuestRead(addr, self)) {
                if (shares == 1) held.fetch_add(1, std::memory_order_relaxed);
                returnToGuest(interpreter, 0);
                r.handled = true;
                return true;
            }
        }
        mutex_contended_.fetch_add(1, std::memory_order_relaxed);
        // How long any context waits before it stops asking and takes the
        // section. Shared by branch (1)'s callback bound and branch (3)'s
        // retry loop, because it is one judgement -- past a second the guest
        // is not going to hand it over -- and having it twice invited them to
        // drift apart.
        constexpr double kMainLockSeconds = 1.0;
        if (trying) {
            // Answered late when the same context has been failing this same
            // address for longer than a poll takes.
            //
            // A failed trylock is a wait that never says so: the guest is told
            // "busy" and comes straight back, and the loop it is in is a wait
            // in everything but name. On a device that costs the poller its
            // own core. Here every ask is a bridge entry, and the bridge is
            // what the holder needs in order to finish and let go -- so the
            // faster the poll, the slower the thing it is waiting for. See
            // kTryPollGrace for the measurement.
            //
            // Only against a holder on a host thread of its own, which is the
            // same question branch (3a) asks: that context is running and will
            // reach its unlock whatever this one does, and what it needs is
            // for this one to be out of the section. Any other holder -- the
            // main context, a slot no callback holds any more -- is not helped
            // by this one sleeping.
            //
            // A dense run of failures, not a count of them: successes are
            // answered on the lock-free path and never arrive here, so a plain
            // counter could not tell one long poll from a hundred short ones a
            // second apart.
            if (mutexHeldByHostedThread(addr)) {
                static thread_local uint32_t poll_addr = 0;
                static thread_local double poll_since = 0.0, poll_last = 0.0;
                const double now = CFAbsoluteTimeGetCurrent();
                if (addr != poll_addr || now - poll_last > kTryPollGrace) {
                    poll_addr = addr;
                    poll_since = now;
                }
                poll_last = now;
                if (now - poll_since > kTryPollGrace) {
                    mutex_poll_yields_.fetch_add(1, std::memory_order_relaxed);
                    yieldGuestTurn(kTryPollYield);
                    // Somebody else was in the bridge while this context
                    // slept; see branch (1) for why current_ has to be put
                    // back before returning to the guest.
                    current_ = &interpreter;
                }
            }
            // And who it is, once a poll has gone on long enough to be a
            // stall rather than a wait: a holder that is a context which has
            // ended, or one parked on something this poller must do, is
            // never going to answer, and "busy" a million times says neither.
            // A guest's own mutex class may poll trylock and usleep
            // for ever on the main context with nothing else running.
            {
                static thread_local uint32_t stall_addr = 0;
                static thread_local double stall_since = 0.0, stall_last = 0.0;
                static std::atomic<uint32_t> said{0};
                const double now = CFAbsoluteTimeGetCurrent();
                // A run of asks with no gap longer than a poll's own sleep is
                // one wait; anything else starts the clock again.
                const bool same_wait = addr == stall_addr && now - stall_last < 0.5;
                stall_last = now;
                if (!same_wait) {
                    stall_addr = addr;
                    stall_since = now;
                } else if (stall_since > 0 && now - stall_since > 2.0) {
                    stall_since = -1.0;  // once per address and thread
                    if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
                        const uint32_t owner = guestMutexOwner(addr);
                        const GuestThread* t = owner ? threadForIdentity(owner) : nullptr;
                        NSLog(@"ios32: context %#x has polled guest mutex %#x for 2 s; "
                              @"it is held by context %#x, %s%s%s%s",
                              self, addr, owner,
                              !owner ? "nobody (freed between asks)"
                              : !t   ? "the main context or one with no record"
                              : t->adopted ? "a callback's, still running"
                              : t->hosted  ? "a guest thread on a host thread of its own"
                                           : "a slot no callback holds any more",
                              t && t->done ? ", done" : "",
                              t && (t->wait_cond || t->wait_sem) ? ", waiting on a condition" : "",
                              t && t->sleep_until > 0 ? ", asleep" : "");
                    }
                }
            }
            returnToGuest(interpreter, spin_try ? 0 : 16 /* EBUSY */);
            r.handled = true;
            return true;
        }
        // ---- (1) a host thread that runs this context and nothing else
        //
        // A guest thread's or a callback's, and the one real wait of the
        // branches here. The bridge is given up *first*: the holder
        // cannot reach its own pthread_mutex_unlock without entering the
        // bridge, so waiting with it held is not a slow path but an immediate
        // deadlock. Ordering is guest_lock_ -> mutex_table_ everywhere, and
        // this path holds only the second, so it cannot close a cycle with the
        // first.
        //
        // The predicate takes the mutex itself, under the table lock the wait
        // hands it. That is what makes the hand-off atomic: between a
        // condition_variable that only reported the mutex free and the acquire
        // that followed it, a third context could take it, and the wait would
        // have returned to a guest that then walked into somebody else's
        // section holding nothing.
        if (own_host_thread_) {
            mutex_waits_.fetch_add(1, std::memory_order_relaxed);
            GuestMutex& m = *guestMutexMake(addr);
            // Whether the host thread underneath this context is one the
            // bridge made or one a framework lent it for a callback. It
            // changes what an unbounded wait costs: a guest thread that waits
            // for ever holds up the guest, and a callback that waits for ever
            // may be holding up whoever is waiting on the callback --
            // dispatch_sync from the main thread is one, and the main thread
            // is where the holder often is. See adoptCallbackContext.
            //
            // A thread's body adopts the same kind of slot but is not lent
            // anything: the host thread is the guest's own, and nobody is
            // waiting for it to return. It waits as a hosted thread does,
            // because taking the section over is two contexts inside it. One
            // app's sound loader did that after one second, and the main
            // context faulted. See GuestThread::thread_body.
            const bool lent_thread = current_thread_ &&
                                     current_thread_->adopted &&
                                     !current_thread_->thread_body;
            if (lent_thread)
                callback_mutex_waits_.fetch_add(1, std::memory_order_relaxed);
            // Raised before the first time the predicate below looks at the
            // mutex, and lowered after the last. See MutexSleeper.
            const MutexSleeper sleeper(mutex_sleepers_);
            // And what this context is blocked on, for whoever is blocked on
            // it: this wait has no bound, so if the holder is waiting on
            // something this context holds, nothing here will ever notice. The
            // main context's branch below does the noticing; this is the half
            // it reads. See contextWaitingFor.
            const MutexWaiting waiting(
                current_thread_ ? current_thread_->waits_for : main_waits_for_,
                addr);
            // Asleep, to a context waiting for this thread to stop.
            rtNoteEvent();
            const LentTurn lent = lendGuestTurn();
            bool got = false;
            {
                std::unique_lock<std::mutex> lk(mutex_table_);
                auto ready = [&] {
                    // A teardown ends this wait whatever the mutex says. The
                    // caller then walks into the section holding nothing,
                    // which is correct in the only world that follows: its
                    // next slice boundary sees the same flag and it stops.
                    if (stop_threads_.load(std::memory_order_relaxed))
                        return true;
                    // The same swap the uncontended path makes. Not a read
                    // and a write under this lock: the fast path takes the
                    // mutex without the lock, so a plain read-modify-write
                    // here would exclude nothing.
                    return takeGuestMutexSlot(m, self) != 0;
                };
                if (!lent_thread) {
                    // Waited out, but never in silence. This is the one wait
                    // in the table with no bound and no report, and the shape
                    // it cannot distinguish is the one worth finding: a guest
                    // thread of its own blocked for ever on a mutex the main
                    // context is holding is a deadlock, and the only trace it
                    // leaves is a thread standing on _pthread_mutex_lock in
                    // the stall watch's list -- which looks exactly like a
                    // thread that took the lock a moment ago. The main
                    // context's own wait says so after a second (branch 3a);
                    // this one said nothing at all. Same clock, same words.
                    for (uint64_t round = 1; !got; ++round) {
                        got = mutex_free_.wait_for(
                            lk, std::chrono::duration<double>(kMutexStallWarn),
                            ready);
                        if (got) break;
                        NSLog(@"ios32: a guest thread has waited %.0f s for "
                              @"guest mutex %#x, held by context %#x",
                              round * kMutexStallWarn, addr,
                              m.owner.load(std::memory_order_relaxed));
                    }
                } else {
                    // The same bound the main context's retry loop uses, for
                    // the same reason: past it the choice is between the
                    // guest's guarantee and the app, and a callback that
                    // never returns takes a framework's thread with it.
                    got = mutex_free_.wait_for(
                        lk, std::chrono::duration<double>(kMainLockSeconds),
                        ready);
                }
            }
            regainGuestTurn(lent);
            // And running again, said now rather than when `waiting` goes
            // at the end of this block: rtWait reads waits_for as a thread
            // asleep.
            if (current_thread_)
                current_thread_->waits_for.store(0, std::memory_order_seq_cst);
            if (!got) {
                // Ran the bound out. Take it over exactly as branch (3) does,
                // and say so: this is the one line that would tell us the
                // wait was the wrong answer for callbacks.
                std::lock_guard<std::mutex> g(mutex_table_);
                const uint32_t was =
                    m.owner.exchange(self, std::memory_order_seq_cst);
                m.depth.store(1, std::memory_order_relaxed);
                ++mutex_takeovers_;
                const uint64_t n = callback_mutex_seized_.fetch_add(
                                       1, std::memory_order_relaxed) + 1;
                if (n <= 8)
                    NSLog(@"ios32: a framework callback waited %.0f s for "
                          @"guest mutex %#x and took it from %#x",
                          kMainLockSeconds, addr, was);
                if (GuestThread* h = threadForIdentity(was))
                    dropHeldCount(h->locks_held);
                else if (was)
                    dropHeldCount(main_locks_);
            }
            // Somebody else was in the bridge while this context waited, and
            // dispatch's first act is `current_ = &interpreter`. Put it back:
            // current_ names the interpreter a re-entrant call continues on,
            // and the guest this returns to is about to be that one. (It is
            // also the reason current_ is on step 2's list: one shared slot
            // cannot name a per-thread fact for ever.)
            current_ = &interpreter;
            held.fetch_add(1, std::memory_order_relaxed);
            ++lock_moves_[kLockWaited];
            mark_mode();
            returnToGuest(interpreter, 0);
            r.handled = true;
            return true;
        }
        // (A branch (2) was a cooperative worker's, parked on the trap and
        // retried each bite; that scheduler is gone, and every context with a
        // record of its own is in branch (1).)
        //
        // ---- (3a) the main context, against a holder that has a host thread
        //
        // The one case where waiting is right and taking over is not. The
        // main context may not block for a holder that cannot be relied on
        // to let go, but a holder running on a core of its own -- a guest
        // thread, or a callback on a framework's thread -- will reach its
        // unlock. Taking that
        // mutex over is not a slow path made fast, it is two contexts inside
        // one critical section, which is the thing this table exists to
        // prevent, and it poisons the mutex besides: the real owner's unlock
        // then arrives as a stranger's and is refused.
        //
        // Here since guest threads started getting real time. The pump in the
        // loop below advances no thread, so its 4096 rounds once cost about a
        // millisecond between them -- measured:
        // **eight takeovers in one run of a guest, the first four inside
        // four milliseconds of the app starting**, after which two guest
        // threads sat on _pthread_mutex_lock for the rest of the run and the
        // movie decoder stopped.
        //
        // The bridge and the turn both go for the length of the wait, for the
        // reason branch (1) gives: the holder cannot reach its own unlock
        // without the bridge, and it may want the turn on the way.
        //
        // And those are not all the holder may want. A UI send it makes is
        // remade on the main thread (see runOnMainThread), and this is the
        // main thread, standing here and nowhere near its run loop: the
        // holder waits for this thread to take the send while this thread
        // waits for the holder's unlock. Nothing is stuck for good -- the
        // send is made on the holder's own thread after kMainHopGiveUp -- but
        // that is ten seconds a send, and UIKit promises nothing about a send
        // made there: of two guests whose loaders put their progress on the
        // screen with a mutex held, one died and the other's screen was left
        // in pieces. So the wait is in slices of kMutexHopSlice with the
        // pending sends run between them, as the main thread's waits on a
        // lock or a condition object run them. The report keeps the
        // one-second clock it had.
        // IOS32_MUTEX_WAIT_HOPS=0 runs none, for the arm of `m32run
        // --mainhops` that has to see the send wait.
        if (mutexHeldByHostedThread(addr)) {
            static const bool serves_hops = [] {
                const char* v = getenv("IOS32_MUTEX_WAIT_HOPS");
                return !(v && v[0] == '0');
            }();
            uint32_t got = 0;
            GuestMutex& m = *guestMutexMake(addr);
            // Raised for the whole of the retry loop and not once per round:
            // a release that lands between two rounds is one this context is
            // still registered for. See MutexSleeper.
            const MutexSleeper sleeper(mutex_sleepers_);
            const MutexWaiting waiting(
                current_thread_ ? current_thread_->waits_for : main_waits_for_,
                addr);
            // Standing still for the length of the wait; see MainParked.
            const MainParked parked(*this, interpreter);
            const double began = CFAbsoluteTimeGetCurrent();
            for (uint64_t round = 1;;) {
                const LentTurn lent = lendGuestTurn();
                {
                    std::unique_lock<std::mutex> lk(mutex_table_);
                    mutex_free_.wait_for(
                        lk, std::chrono::duration<double>(kMutexHopSlice), [&] {
                            if (stop_threads_.load(std::memory_order_relaxed))
                                return true;
                            got = takeGuestMutexSlot(m, self);
                            return got != 0;
                        });
                }
                // The holder's UI sends, and any other worker's, with the
                // turn and the bridge still lent: that is how the main
                // thread's other waits run them (see waitGuestCondition), a
                // send is the framework's work and belongs outside the
                // section, and whatever it calls back in the guest asks for
                // the turn as any callback does.
                //
                // Not while this context is published as standing still,
                // though: a collector that has stopped the world is reading
                // the registers it stopped with, and a callback is guest
                // code. So the standing still is taken back first -- which
                // waits out a stop asked meanwhile, as the end of this wait
                // does -- and published again afterwards, along with the
                // address this context waits for: a callback that waited for
                // a mutex of its own has cleared both on its way out.
                if (!got && serves_hops && !shut_down_ &&
                    !stop_threads_.load(std::memory_order_relaxed) && mainHopsPending()) {
                    const bool published = machThreadsHonest();
                    if (published) holdMainStill(interpreter, false);
                    runPendingMainHops();
                    if (published) holdMainStill(interpreter, true);
                    main_waits_for_.store(addr, std::memory_order_seq_cst);
                }
                regainGuestTurn(lent);
                // See branch (1): somebody else was in the bridge meanwhile
                // and dispatch's first act is `current_ = &interpreter`.
                current_ = &interpreter;
                if (got) break;
                // A teardown ends this wait whatever the mutex says, exactly
                // as it ends branch (1)'s: the predicate answers true on the
                // flag without taking anything, so `got` is still zero and
                // there is nothing here to wait for any more.
                if (stop_threads_.load(std::memory_order_relaxed)) break;
                // The holder finished, or was never really hosted: the loop
                // below is the right answer for whatever holds it now.
                if (!mutexHeldByHostedThread(addr)) break;
                // And a goodbye whose budget is spent waits no longer, as its
                // condition waits do not (see waitGuestCondition): the holder
                // is on a core of its own, but nothing says it is ever coming
                // back. A guest's audio thread can decode with its lock held,
                // in a loop that ends only when the decoder has produced the
                // stream's whole length -- and a decoder that produces a little
                // short of it never lets go. -applicationWillTerminate: that
                // asks for that lock left the main thread here five minutes,
                // with the crawl's restart behind it.
                if (goodbyeOverran()) break;
                // What follows is once a second, as it was before the wait
                // was cut into slices.
                if (CFAbsoluteTimeGetCurrent() - began < round * kMutexStallWarn) continue;
                const uint64_t this_round = round++;
                // A wait that is never coming free is a deadlock, and a
                // deadlock nobody can see is worse than a crash. Same shape as
                // enterBridge's stall report, and for the same reason.
                const uint32_t holder = m.owner.load(std::memory_order_relaxed);
                const uint32_t theirs = contextWaitingFor(holder);
                NSLog(@"ios32: main has waited %.0f s for guest mutex %#x, held"
                      @" by %#x on a host thread of its own, which is itself"
                      @" waiting for %#x (held by %#x)",
                      this_round * kMutexStallWarn, addr, holder, theirs,
                      theirs ? guestMutexOwner(theirs) : 0);
                // And sometimes it is provably never coming free. The holder
                // runs on a core of its own, which is why this wait has no
                // bound -- but a holder that is itself blocked on a mutex
                // *this* context holds will not reach its unlock however long
                // anybody waits. Two contexts, two mutexes, opposite order: a
                // cycle, and a cycle is a deadlock whatever the code around it
                // meant.
                //
                // Broken here rather than anywhere else because the main
                // context is the one that must not stop: its wait holds the
                // run loop, the pump and the screen. The section is taken over
                // exactly as branch (3) takes one over past its bound, and for
                // the same reason -- two contexts inside one critical section
                // is bad, and an app that never draws again is worse.
                //
                // A Unity guest's stage load shows it. Its main thread can
                // take Mono's lock and ask for a loader's while the loader holds
                // that one and asks for Mono's. Both waits were unbounded, so
                // the guest sat on its loading screen as long as anyone left it,
                // at fifteen frames a second and with nothing else wrong.
                if (!theirs || guestMutexOwner(theirs) != self) continue;
                {
                    std::lock_guard<std::mutex> g(mutex_table_);
                    const uint32_t was =
                        m.owner.exchange(self, std::memory_order_seq_cst);
                    m.depth.store(1, std::memory_order_relaxed);
                    ++mutex_takeovers_;
                    if (GuestThread* h = threadForIdentity(was)) {
                        dropHeldCount(h->locks_held);
                    } else if (was) {
                        dropHeldCount(main_locks_);
                    }
                }
                NSLog(@"ios32: guest mutex %#x is held by %#x, which is waiting"
                      @" for %#x, which main holds -- a deadlock; main takes"
                      @" %#x",
                      addr, holder, theirs, addr);
                got = 1;
                break;
            }
            if (got) {
                if (got <= 1) {
                    held.fetch_add(1, std::memory_order_relaxed);
                    ++lock_moves_[kLockHosted];
                    mark_mode();
                }
                returnToGuest(interpreter, 0);
                r.handled = true;
                return true;
            }
            // Out of the wait without the mutex because the goodbye ran out
            // of time. Not taken over: the holder is running, and two
            // contexts in one section is worse than a goodbye that does not
            // finish. The call is abandoned instead, as a send that waited
            // past the budget is, and no more goodbyes are told -- this one
            // stopped holding whatever it had taken on the way here.
            if (goodbyeOverran()) {
                goodbye_cut_short_.store(true, std::memory_order_relaxed);
                r.error = "the goodbye ran out of time while main waited for a guest "
                          "mutex a thread of the guest's held";
                return true;
            }
        }
        // ---- (3) the main context, against any other holder
        //
        // A holder that mutexHeldByHostedThread does not answer for: one
        // that ended with the mutex held, one that stopped being hosted while
        // (3a) waited, a thread made after the stop began, which nothing will
        // run. None of them is sure to let go, so the main context retries a
        // bounded number of times and then takes the section over. (Until
        // 2026-12 a cooperative guest thread was the holder here, and the pump
        // in this loop was what ran it to its unlock.)
        //
        // The pump unpaced, for the guest work that is not a thread: the
        // paced pump declines when the last one was under its interval ago,
        // and 4096 declines is a spin that runs nothing.
        //
        // handOverGuestTurn as well as the pump, because the holder may be a
        // context that wants the turn back: a framework callback holds the
        // turn while it runs guest code, and a context that has one of its own
        // gives the bridge up to wait and needs it back to reach its unlock.
        // That second case is the ABBA -- main holding the bridge across its
        // whole retry loop against a waiter holding the mutex and wanting the
        // bridge -- and the handover is what breaks it. regainGuestTurn counts
        // itself in guest_turn_wanted_ precisely so the offer is not made to
        // nobody. Bounded in wall clock and not only in rounds.
        constexpr int kMainLockSpins = 4096;
        const double give_up = CFAbsoluteTimeGetCurrent() + kMainLockSeconds;
        // And here too. This loop retries rather than sleeping, but between
        // two rounds it is standing at the same trap with the same
        // registers, and a collector asking in that window gets an answer
        // instead of a refusal. See MainParked.
        const MainParked parked(*this, interpreter);
        uint32_t depth = 0;
        for (int spin = 0; spin < kMainLockSpins && !depth; ++spin) {
            libc_.requestYield();
            if (!pumping_) pumpThreads(false);
            handOverGuestTurn();
            depth = takeGuestMutex(addr, self);
            if (!depth && CFAbsoluteTimeGetCurrent() >= give_up) break;
        }
        if (!depth) {
            // Past the bound the section is taken over, which is exactly the
            // old no-op behaviour plus a diagnostic -- and it is still the
            // right answer, because the alternative for a main context that
            // cannot block is to hang the app. A holder on a core of its own
            // never reaches it: that one is waited for, in branch (3a).
            std::lock_guard<std::mutex> g(mutex_table_);
            GuestMutex& m = *guestMutexMakeLocked(addr);
            // One swap, so that the name in the log is the owner this
            // actually took it from rather than one read a moment earlier.
            // The depth goes second for the reason the destroy path gives:
            // the loser of this swap may still be letting go, and its
            // compare-and-swap on `owner` will fail because the owner is no
            // longer it.
            const uint32_t was = m.owner.exchange(self, std::memory_order_seq_cst);
            m.depth.store(1, std::memory_order_relaxed);
            if (was) m.taken_over.store(1, std::memory_order_relaxed);
            ++mutex_takeovers_;
            if (mutex_takeovers_ <= 8)
                NSLog(@"ios32: main took over mutex %#x held by %#x", addr, was);
            forget(was);
        }
        if (depth <= 1) {
            held.fetch_add(1, std::memory_order_relaxed);
            ++lock_moves_[kLockTakeover];
            mark_mode();
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return true;
    }
    return false;
}

// Which case in ObjCBridge::dispatch's switch a symbol may enter at.
//
// Derived from the chain's own conditions, the five prefix gates
// (_objc_setAssoci / _objc_getAssoci, _ios32_msgorig_, _SecItem, _dispatch_,
// ___cxa_guard_) and the guest-mutex line included -- that last one is not a
// comparison at all but a call to dispatchGuestMutex, which answers
// _pthread_mutex_ and _pthread_rwlock_ and nothing else, so it is claimed as
// the prefix it tests.
// A name this does not list enters at 0, which is the whole chain.
//
// Sorted by name; read once per import at load and never on a trap.
namespace {
struct ObjCEntry {
    const char* name;
    uint16_t sec;
};
constexpr ObjCEntry kObjCEntry[] = {
    {"_CFAbsoluteTimeGetCurrent", 104},
    {"_CFBinaryHeapAddValue", 92},
    {"_CFBinaryHeapApplyFunction", 92},
    {"_CFBinaryHeapContainsValue", 92},
    {"_CFBinaryHeapCreate", 91},
    {"_CFBinaryHeapGetMinimum", 92},
    {"_CFBinaryHeapGetMinimumIfPresent", 92},
    {"_CFBinaryHeapGetValues", 92},
    {"_CFDictionaryApplyFunction", 88},
    {"_CFFileDescriptorCreate", 138},
    {"_CFGetRetainCount", 108},
    {"_CFNotificationCenterAddObserver", 89},
    {"_CFNotificationCenterRemoveEveryObserver", 90},
    {"_CFNotificationCenterRemoveObserver", 90},
    {"_CFPropertyListCreateWithData", 107},
    {"_CFRelease", 108},
    {"_CFRunLoopObserverCreate", 138},
    {"_CFRunLoopObserverCreateWithHandler", 87},
    {"_CFRunLoopPerformBlock", 86},
    {"_CFRunLoopRun", 110},
    {"_CFRunLoopRunInMode", 109},
    {"_CFRunLoopSourceCreate", 85},
    {"_CFRunLoopStop", 110},
    {"_CFRunLoopTimerCreate", 138},
    {"_CFRunLoopTimerCreateWithHandler", 138},
    {"_CFRunLoopTimerGetContext", 138},
    {"_CFSocketCreate", 111},
    {"_CFSocketCreateConnectedToSocketSignature", 111},
    {"_CFSocketCreateWithNative", 111},
    {"_CFSocketCreateWithSocketSignature", 111},
    {"_CFSocketInvalidate", 111},
    {"_CFStringAppendFormat", 94},
    {"_CFStringConvertNSStringEncodingToEncoding", 106},
    {"_CFStringCreateWithFormat", 94},
    {"_CFStringCreateWithFormatAndArguments", 94},
    {"_CFStringGetCStringPtr", 28},
    {"_CFStringGetCharactersPtr", 28},
    {"_CFURLCreateStringByAddingPercentEscapes", 105},
    {"_CFURLCreateStringByReplacingPercentEscapesUsingEncoding", 105},
    {"_CFUUIDCreateFromUUIDBytes", 103},
    {"_CFUUIDGetUUIDBytes", 102},
    {"_CLLocationCoordinate2DIsValid", 21},
    {"_CLLocationCoordinate2DMake", 21},
    {"_CVOpenGLESTextureCacheCreate", 138},
    {"_CVOpenGLESTextureCacheCreateTextureFromImage", 138},
    {"_CVOpenGLESTextureCacheFlush", 138},
    {"_CVOpenGLESTextureGetCleanTexCoords", 138},
    {"_CVOpenGLESTextureGetName", 138},
    {"_CVOpenGLESTextureGetTarget", 138},
    {"_CVOpenGLESTextureIsFlipped", 138},
    {"_MKCoordinateForMapPoint", 21},
    {"_MKCoordinateRegionMakeWithDistance", 21},
    {"_MKMapPointForCoordinate", 21},
    {"_MKMapRectContainsPoint", 21},
    {"_MKMapRectContainsRect", 21},
    {"_MSHookFunction", 40},
    {"_MSHookMessageEx", 38},
    {"_NSAllocateObject", 50},
    {"_NSClassFromString", 11},
    {"_NSCopyObject", 12},
    {"_NSFullUserName", 137},
    {"_NSGetSizeAndAlignment", 84},
    {"_NSGetUncaughtExceptionHandler", 118},
    {"_NSHomeDirectory", 101},
    {"_NSHomeDirectoryForUser", 137},
    {"_NSLog", 112},
    {"_NSLogv", 112},
    {"_NSSearchPathForDirectoriesInDomains", 99},
    {"_NSSelectorFromString", 97},
    {"_NSSetUncaughtExceptionHandler", 117},
    {"_NSStringFromClass", 95},
    {"_NSStringFromProtocol", 42},
    {"_NSStringFromSelector", 96},
    {"_NSTemporaryDirectory", 100},
    {"_NSUserName", 137},
    {"_SecAddSharedWebCredential", 72},
    {"_SecItemAdd", 71},
    {"_SecItemCopyMatching", 71},
    {"_SecItemDelete", 71},
    {"_SecItemUpdate", 71},
    {"_SecKeyDecrypt", 93},
    {"_SecKeyEncrypt", 93},
    {"_SecKeyGeneratePair", 71},
    {"_SecKeyRawSign", 93},
    {"_SecRequestSharedWebCredential", 72},
    {"_SecTrustCopyInfo", 16},
    {"_SecTrustEvaluate", 16},
    {"_UIAccessibilityRequestGuidedAccessSession", 16},
    {"_UIApplicationMain", 98},
    {"__NSDictionaryOfVariableBindings", 83},
    {"__NSGetSizeAndAlignment", 84},
    {"___cxa_guard_abort", 74},
    {"___cxa_guard_acquire", 74},
    {"___cxa_guard_release", 74},
    {"__dyld_register_func_for_add_image", 25},
    {"__dyld_register_func_for_remove_image", 27},
    {"__objc_deallocOnMainThreadHelper", 116},
    {"__objc_msgForward", 5},
    {"__objc_msgForward_stret", 6},
    {"__objc_rootAutorelease", 13},
    {"__objc_rootRetain", 13},
    {"_asl_add_log_file", 14},
    {"_asl_add_output_file", 14},
    {"_asl_close", 14},
    {"_asl_free", 14},
    {"_asl_log", 14},
    {"_asl_new", 14},
    {"_asl_open", 14},
    {"_asl_release", 14},
    {"_asl_remove_log_file", 14},
    {"_asl_remove_output_file", 14},
    {"_asl_send", 14},
    {"_asl_set", 14},
    {"_asl_set_filter", 14},
    {"_asl_unset", 14},
    {"_asl_vlog", 14},
    {"_bsearch", 81},
    {"_class_addIvar", 121},
    {"_class_addMethod", 49},
    {"_class_addProperty", 58},
    {"_class_addProtocol", 41},
    {"_class_conformsToProtocol", 41},
    {"_class_copyIvarList", 59},
    {"_class_copyMethodList", 57},
    {"_class_copyPropertyList", 60},
    {"_class_copyProtocolList", 60},
    {"_class_createInstance", 50},
    {"_class_getClassMethod", 31},
    {"_class_getClassVariable", 64},
    {"_class_getImageName", 42},
    {"_class_getInstanceMethod", 31},
    {"_class_getInstanceSize", 29},
    {"_class_getInstanceVariable", 64},
    {"_class_getIvarLayout", 70},
    {"_class_getMethodImplementation", 30},
    {"_class_getMethodImplementation_stret", 30},
    {"_class_getName", 52},
    {"_class_getProperty", 53},
    {"_class_getSuperclass", 52},
    {"_class_getWeakIvarLayout", 70},
    {"_class_isMetaClass", 129},
    {"_class_replaceMethod", 37},
    {"_class_replaceProperty", 58},
    {"_class_respondsToSelector", 130},
    {"_class_setSuperclass", 121},
    {"_dispatch_activate", 74},
    {"_dispatch_after", 74},
    {"_dispatch_after_f", 74},
    {"_dispatch_apply", 74},
    {"_dispatch_apply_f", 74},
    {"_dispatch_assert_queue$V2", 74},
    {"_dispatch_assert_queue_barrier", 74},
    {"_dispatch_assert_queue_not$V2", 74},
    {"_dispatch_async", 74},
    {"_dispatch_async_f", 74},
    {"_dispatch_barrier_async", 74},
    {"_dispatch_barrier_async_f", 74},
    {"_dispatch_barrier_sync", 74},
    {"_dispatch_barrier_sync_f", 74},
    {"_dispatch_block_cancel", 74},
    {"_dispatch_block_create", 74},
    {"_dispatch_block_create_with_qos_class", 74},
    {"_dispatch_block_notify", 74},
    {"_dispatch_block_testcancel", 74},
    {"_dispatch_block_wait", 74},
    {"_dispatch_data_apply", 74},
    {"_dispatch_data_copy_region", 74},
    {"_dispatch_data_create", 74},
    {"_dispatch_data_create_concat", 74},
    {"_dispatch_data_create_map", 74},
    {"_dispatch_data_create_subrange", 74},
    {"_dispatch_data_get_size", 74},
    {"_dispatch_debug", 74},
    {"_dispatch_get_context", 74},
    {"_dispatch_get_current_queue", 74},
    {"_dispatch_get_global_queue", 74},
    {"_dispatch_get_specific", 74},
    {"_dispatch_group_async", 74},
    {"_dispatch_group_async_f", 74},
    {"_dispatch_group_create", 74},
    {"_dispatch_group_enter", 74},
    {"_dispatch_group_leave", 74},
    {"_dispatch_group_notify", 74},
    {"_dispatch_group_wait", 74},
    {"_dispatch_io_close", 74},
    {"_dispatch_io_create", 74},
    {"_dispatch_io_create_with_io", 74},
    {"_dispatch_io_create_with_path", 74},
    {"_dispatch_io_read", 74},
    {"_dispatch_io_set_high_water", 74},
    {"_dispatch_io_set_interval", 74},
    {"_dispatch_io_set_low_water", 74},
    {"_dispatch_io_write", 74},
    {"_dispatch_ios32_call", 74},
    {"_dispatch_once", 74},
    {"_dispatch_once_f", 74},
    {"_dispatch_queue_attr_make_initially_inactive", 74},
    {"_dispatch_queue_attr_make_with_autorelease_frequency", 74},
    {"_dispatch_queue_attr_make_with_qos_class", 74},
    {"_dispatch_queue_create", 74},
    {"_dispatch_queue_create_with_target$V2", 74},
    {"_dispatch_queue_get_label", 74},
    {"_dispatch_queue_get_qos_class", 74},
    {"_dispatch_queue_get_specific", 74},
    {"_dispatch_queue_set_specific", 74},
    {"_dispatch_read", 74},
    {"_dispatch_release", 74},
    {"_dispatch_resume", 74},
    {"_dispatch_retain", 74},
    {"_dispatch_semaphore_create", 74},
    {"_dispatch_semaphore_signal", 74},
    {"_dispatch_semaphore_wait", 74},
    {"_dispatch_set_context", 74},
    {"_dispatch_set_finalizer_f", 74},
    {"_dispatch_set_target_queue", 74},
    {"_dispatch_source_cancel", 74},
    {"_dispatch_source_create", 74},
    {"_dispatch_source_get_data", 74},
    {"_dispatch_source_get_handle", 74},
    {"_dispatch_source_get_mask", 74},
    {"_dispatch_source_merge_data", 74},
    {"_dispatch_source_set_cancel_handler", 74},
    {"_dispatch_source_set_event_handler", 74},
    {"_dispatch_source_set_event_handler_f", 74},
    {"_dispatch_source_set_registration_handler", 74},
    {"_dispatch_source_set_timer", 74},
    {"_dispatch_source_testcancel", 74},
    {"_dispatch_suspend", 74},
    {"_dispatch_sync", 74},
    {"_dispatch_sync_f", 74},
    {"_dispatch_time", 74},
    {"_dispatch_walltime", 74},
    {"_dispatch_write", 74},
    {"_dladdr", 15},
    {"_getsectbynamefromheader", 26},
    {"_getsectdata", 26},
    {"_getsectdatafromheader", 26},
    {"_getsectiondata", 26},
    {"_heapsort", 82},
    {"_heapsort_b", 82},
    {"_host_statistics", 17},
    {"_host_statistics64", 17},
    {"_imp_getBlock", 35},
    {"_imp_implementationWithBlock", 34},
    {"_imp_removeBlock", 36},
    {"_ios32_native_block", 19},
    {"_ivar_getName", 65},
    {"_ivar_getOffset", 65},
    {"_ivar_getTypeEncoding", 65},
    {"_mergesort", 82},
    {"_mergesort_b", 82},
    {"_method_copyArgumentType", 69},
    {"_method_copyReturnType", 69},
    {"_method_exchangeImplementations", 32},
    {"_method_getDescription", 33},
    {"_method_getImplementation", 33},
    {"_method_getName", 33},
    {"_method_getNumberOfArguments", 69},
    {"_method_getTypeEncoding", 33},
    {"_method_invoke", 33},
    {"_method_setImplementation", 33},
    {"_objc_alloc", 0},
    {"_objc_allocWithZone", 0},
    {"_objc_alloc_init", 0},
    {"_objc_allocateClassPair", 120},
    {"_objc_autorelease", 132},
    {"_objc_autoreleasePoolPop", 136},
    {"_objc_autoreleasePoolPush", 135},
    {"_objc_autoreleaseReturnValue", 132},
    {"_objc_constructInstance", 125},
    {"_objc_copyClassList", 123},
    {"_objc_copyClassNamesForImage", 124},
    {"_objc_copyImageNames", 42},
    {"_objc_copyProtocolList", 42},
    {"_objc_copyStruct", 115},
    {"_objc_copyWeak", 133},
    {"_objc_destroyWeak", 133},
    {"_objc_destructInstance", 22},
    {"_objc_disposeClassPair", 127},
    {"_objc_enumerationMutation", 116},
    {"_objc_getAssociatedObject", 20},
    {"_objc_getClass", 11},
    {"_objc_getClassList", 123},
    {"_objc_getMetaClass", 54},
    {"_objc_getProperty", 114},
    {"_objc_getProtocol", 42},
    {"_objc_getRequiredClass", 11},
    {"_objc_initWeak", 133},
    {"_objc_initializeClassPair", 126},
    {"_objc_loadClassref", 11},
    {"_objc_loadWeak", 133},
    {"_objc_loadWeakRetained", 133},
    {"_objc_lookUpClass", 11},
    {"_objc_moveWeak", 133},
    {"_objc_msgSend", 1},
    {"_objc_msgSendSuper", 7},
    {"_objc_msgSendSuper2", 3},
    {"_objc_msgSendSuper2_stret", 4},
    {"_objc_msgSendSuper_stret", 8},
    {"_objc_msgSend_stret", 2},
    {"_objc_opt_class", 0},
    {"_objc_opt_isKindOfClass", 0},
    {"_objc_opt_new", 0},
    {"_objc_opt_respondsToSelector", 0},
    {"_objc_opt_self", 0},
    {"_objc_readClassPair", 122},
    {"_objc_registerClassPair", 121},
    {"_objc_release", 132},
    {"_objc_releaseAndReturn", 132},
    {"_objc_removeAssociatedObjects", 20},
    {"_objc_retain", 132},
    {"_objc_retainAutorelease", 132},
    {"_objc_retainAutoreleaseReturnValue", 132},
    {"_objc_retainAutoreleasedReturnValue", 132},
    {"_objc_retainBlock", 131},
    {"_objc_retain_x0", 132},
    {"_objc_setHook_getClass", 126},
    {"_objc_setHook_getImageName", 126},
    {"_objc_setProperty", 113},
    {"_objc_setProperty_atomic", 113},
    {"_objc_setProperty_atomic_copy", 113},
    {"_objc_setProperty_nonatomic", 113},
    {"_objc_setProperty_nonatomic_copy", 113},
    {"_objc_storeStrong", 134},
    {"_objc_storeWeak", 133},
    {"_objc_terminate", 128},
    {"_objc_unsafeClaimAutoreleasedReturnValue", 132},
    {"_object_dispose", 51},
    {"_object_getClass", 52},
    {"_object_getClassName", 52},
    {"_object_getIndexedIvars", 48},
    {"_object_getInstanceVariable", 67},
    {"_object_getIvar", 66},
    {"_object_isClass", 42},
    {"_object_setClass", 47},
    {"_object_setInstanceVariable", 67},
    {"_object_setIvar", 66},
    {"_property_copyAttributeList", 61},
    {"_property_copyAttributeValue", 62},
    {"_property_getAttributes", 63},
    {"_property_getName", 63},
    {"_protocol_conformsToProtocol", 46},
    {"_protocol_copyMethodDescriptionList", 44},
    {"_protocol_copyPropertyList", 60},
    {"_protocol_copyProtocolList", 45},
    {"_protocol_getMethodDescription", 43},
    {"_protocol_getName", 42},
    {"_protocol_isEqual", 46},
    {"_pthread_cancel", 80},
    {"_pthread_cond_timedwait", 75},
    {"_pthread_cond_timedwait_relative_np", 75},
    {"_pthread_cond_wait", 75},
    {"_pthread_create", 73},
    {"_pthread_detach", 75},
    {"_pthread_exit", 75},
    {"_pthread_get_stackaddr_np", 10},
    {"_pthread_get_stacksize_np", 10},
    {"_pthread_join", 75},
    {"_pthread_kill", 80},
    {"_pthread_mach_thread_np", 9},
    {"_pthread_main_np", 9},
    {"_pthread_self", 9},
    {"_pthread_setcancelstate", 80},
    {"_pthread_setcanceltype", 80},
    {"_pthread_testcancel", 80},
    {"_qsort", 82},
    {"_qsort_b", 82},
    {"_sel_getName", 56},
    {"_sel_getUid", 56},
    {"_sel_isEqual", 55},
    {"_sel_isMapped", 55},
    {"_sel_registerName", 119},
    {"_sem_close", 76},
    {"_sem_open", 76},
    {"_sem_post", 76},
    {"_sem_trywait", 76},
    {"_sem_unlink", 76},
    {"_sem_wait", 76},
    {"_semaphore_create", 76},
    {"_semaphore_destroy", 76},
    {"_semaphore_signal", 76},
    {"_semaphore_signal_all", 76},
    {"_semaphore_timedwait", 76},
    {"_semaphore_wait", 76},
    {"_swift_getInitializedObjCClass", 24},
    {"_swift_getMetatypeMetadata", 24},
    {"_swift_getObjCClassMetadata", 24},
    {"_swift_getObjectType", 24},
    {"_swift_unknownRelease", 23},
    {"_swift_unknownRelease_n", 23},
    {"_swift_unknownRetain", 23},
    {"_swift_unknownRetain_n", 23},
    {"_task_info", 18},
};
}  // namespace

uint16_t ObjCBridge::dispatchSection(const std::string& sym) {
    // The losing arm; see LibcBridge::entrySection, which shares the switch.
    static const bool off = [] {
        const char* v = getenv("IOS32_SECTIONS");
        return v && strcmp(v, "0") == 0;
    }();
    if (off) return 0;
    size_t lo = 0, hi = sizeof kObjCEntry / sizeof kObjCEntry[0];
    while (lo < hi) {
        const size_t mid = (lo + hi) / 2;
        const int c = sym.compare(kObjCEntry[mid].name);
        if (c == 0) return kObjCEntry[mid].sec;
        if (c < 0) hi = mid; else lo = mid + 1;
    }
    return 0;
}

// std::this_thread::sleep_for of nanoseconds, as libc++ mangles it: one of the
// five sleeps dispatch's head holds a worker to; see dispatchBody.
constexpr char kSleepForSymbol[] =
    "__ZNSt3__111this_thread9sleep_forERKNS_6chrono8durationIxNS_5ratioILx1ELx1000000000EEEEE";

// Which of the waits dispatch's head answers on the clock an import is, by its
// name: a Mach message, whose options it reads to tell a receive, one of the
// five sleeps, or neither. Read once per import by classifyImports
// (import_waits_), because the head asks it of every trap that reaches it.
uint8_t ObjCBridge::waitsOfImport(const std::string& name) {
    const Sym sym(name);
    if (sym == "_mach_msg" || sym == "_mach_msg_overwrite") return kWaitsMach;
    if (sym == "_usleep" || sym == "_nanosleep" || sym == kSleepForSymbol || sym == "_sleep" ||
        sym == "_mach_wait_until")
        return kWaitsSleep;
    return kWaitsNot;
}

// A trap, and then what its function's name says the guest now holds.
//
// CoreFoundation's half of the convention msgSend reads off a selector: a
// function with Create or Copy in its name answers with an object its caller
// owns, and gives it back with CFRelease or, toll-free bridged, with a release
// message -- both of which the guest's ledger hears. Unwritten, that reference
// was the one the guest could never give back: a guest's
// `[(NSString*)CFURLCreateStringByAddingPercentEscapes(...) autorelease]`
// was declined as a release it never took, and every escaped string stayed.
//
// Read off the name for every bridge that answers one, hand-written or
// generated: the hand-written ones each call the real function or build an
// object of their own to hand over, and the one that answered an autoreleased
// copy now answers the copy. Only the families whose objects go back through
// CFRelease -- see answersOwnedCFObject.
// libc++'s synchronisation, which in the guest's memory is pthreads: a
// std::mutex and a std::recursive_mutex are a pthread_mutex_t, a
// condition_variable a pthread_cond_t, a std::thread a pthread_t. So each of
// these is the pthread call with its arguments put where that one reads
// them, dispatched as that import -- which keeps one implementation of a
// guest lock rather than two, and lets a wait park the way a pthread wait
// parks. A call that did not finish -- a lock or a wait still blocked, its pc
// left on the trap to be tried again -- gets its own arguments back, because
// the retry arrives as this call and not as the pthread one.
namespace {
