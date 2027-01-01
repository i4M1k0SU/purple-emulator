// Part of core/src/bridge/objc_bridge.mm: the calls of libc++'s <future>, <mutex> and <shared_mutex> that are several pthread calls in a row.

// One such call, its pthread calls made one at a time. Any of them may have
// to wait, and then the whole call comes back as itself: the registers go back
// to what it came with, and `future_phase_` says how far it had got, so that
// it goes on from there. A call that has waited for nothing yet has changed
// nothing either, so that none of it happens twice.
struct ObjCBridge::CxxSteps {
    ObjCBridge& bridge;
    Interpreter& interpreter;
    CpuState& cpu;
    const uint32_t came[4];
    const uint32_t at, back;
    bool kept = false;  // something of this call's is in future_phase_
    BridgeResult last;

    CxxSteps(ObjCBridge& b, Interpreter& i)
        : bridge(b), interpreter(i), cpu(i.cpu()), came{cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]},
          at(cpu.pc()), back(cpu.lr() & ~1u) {
        last.handled = true;
    }

    uint8_t phase() {
        std::lock_guard<std::mutex> held(bridge.cxx_sync_mutex_);
        const auto it = bridge.future_phase_.find(&interpreter);
        kept = it != bridge.future_phase_.end();
        return kept ? it->second : 0;
    }
    void setPhase(uint8_t p) {
        std::lock_guard<std::mutex> held(bridge.cxx_sync_mutex_);
        if (p) bridge.future_phase_[&interpreter] = p;
        else bridge.future_phase_.erase(&interpreter);
        kept = p != 0;
    }

    // One pthread call: false when it has to wait, and again() is the answer.
    bool step(const char* name, std::initializer_list<uint32_t> args) {
        bool finished = false;
        last = bridge.pthreadAs(interpreter, name, args, &finished);
        return finished;
    }
    bool lock(uint32_t mutex) { return step("_pthread_mutex_lock", {mutex}); }
    void unlock(uint32_t mutex) { step("_pthread_mutex_unlock", {mutex}); }
    void wakeOne(uint32_t cv) { step("_pthread_cond_signal", {cv}); }
    void wakeAll(uint32_t cv) { step("_pthread_cond_broadcast", {cv}); }

    // `mutex` held and `ready` so, or false for a wait on `cv` that is not
    // over. `turn` tells the waits of one call apart; those after the first
    // find the mutex held.
    template <class Ready>
    bool holdUntil(uint32_t mutex, uint32_t cv, Ready ready, uint8_t turn = 0) {
        const uint8_t holding = static_cast<uint8_t>(turn * 2 + 1), waiting = holding + 1;
        const uint8_t reached = phase();
        // A wait it was in is finished before anything is looked at, so that
        // it goes on holding the mutex, as from a wait.
        if (reached == waiting) {
            if (!step("_pthread_cond_wait", {cv, mutex})) return false;
            setPhase(holding);
        } else if (reached < holding && turn == 0) {
            if (!lock(mutex)) return false;
            setPhase(holding);
        }
        if (ready()) return true;
        bridge.atWaitersGap();
        const bool woken = step("_pthread_cond_wait", {cv, mutex});
        setPhase(woken ? holding : waiting);
        return woken && ready();
    }

    BridgeResult again() {
        for (int i = 0; i < 4; ++i) cpu.r[i] = came[i];
        cpu.pc() = at;
        return last;
    }
    BridgeResult done(uint32_t answer = 0) {
        if (kept) setPhase(0);
        cpu.r[0] = answer;
        cpu.pc() = back;
        BridgeResult r;
        r.handled = true;
        return r;
    }
    BridgeResult failed(const std::string& why) {
        if (kept) setPhase(0);
        BridgeResult r;
        r.error = why;
        return r;
    }

    // A call of LibcBridge's, inside the section it runs in.
    bool libc(const char* name, std::initializer_list<uint32_t> args, std::string* why) {
        BridgeSection section(bridge);
        int i = 0;
        for (uint32_t v : args) cpu.r[i++] = v;
        return bridge.libc_.call(name, interpreter, bridge, why);
    }
    // An exception out of this call, one LibcBridge holds: the guest goes on
    // at the landing pad that was found for it.
    BridgeResult thrown(uint32_t exception) {
        if (kept) setPhase(0);
        BridgeResult r;
        BridgeSection section(bridge);
        r.handled = bridge.libc_.throwHeldException(exception, interpreter, bridge, &r.error);
        if (r.handled) {
            const uint32_t landing = bridge.libc_.takeResume();
            cpu.pc() = landing ? landing : back;
        }
        return r;
    }
};

// The moment between a waiter's look and its wait, which m32run --setwaitname
// holds a waiter in. Once, and only when that probe asked.
void ObjCBridge::atWaitersGap() {
    if (__builtin_expect(!future_gap_armed_.load(std::memory_order_relaxed), 1)) return;
    std::function<void()> hold;
    {
        std::lock_guard<std::mutex> held(cxx_sync_mutex_);
        if (!future_gap_armed_.exchange(false)) return;
        hold.swap(future_gap_probe_);
    }
    if (hold) hold();
}

// A thread that ends inside one of these calls comes back to none of them, and
// its interpreter is the next thread's.
void ObjCBridge::forgetCxxSteps(const Interpreter* interpreter) {
    std::lock_guard<std::mutex> held(cxx_sync_mutex_);
    future_phase_.erase(interpreter);
}

namespace {
// The shared state of a promise and its futures, an __assoc_sub_state: its
// owners but one, the stored exception, a mutex, a condition variable and the
// bits.
constexpr uint32_t kStateOwners = 4, kStateException = 8, kStateMutex = 12, kStateCv = 56, kStateBits = 84;
constexpr uint32_t kConstructed = 1, kFutureAttached = 2, kReady = 4, kDeferred = 8;
// Where its table has the members a guest may have written over.
constexpr uint32_t kDeletes = 4, kOnZeroShared = 8, kExecute = 12;
// What std::future_errc numbers them.
constexpr uint32_t kFutureAlreadyRetrieved = 1, kPromiseAlreadySatisfied = 2, kNoState = 3, kBrokenPromise = 4;
// A __thread_struct's record (made in LibcBridge): the head of the list of
// what is to be told as the thread ends, and of the states to be made ready
// then. An entry is the next one and its two words.
constexpr uint32_t kRecordTells = 0, kRecordStates = 4;
}  // namespace

// <future>, and what a thread does for it as it ends.
//
// Setting and waiting both take the state's mutex, as libc++'s do. A waiter
// looks at the bit and begins its wait holding it, and the wait lets go of it
// only once it is registered on the condition; a setter takes it around
// setting the bit and broadcasting. These forms are answered at the head of
// dispatchBody, ahead of the bridge's section, so that is the only thing that
// keeps a setter on another host thread from landing between a waiter's look
// and its wait: a guest thread's wait counts the signals sent from the moment
// it is registered, and has no spurious wakeups, so a broadcast made there
// would be slept through until the park's cap. It is as much needed to mark a
// state as having its future: std::async starts the thread that sets the value
// before it makes the future. The owners are counted by the guest's own code
// too, and so at once on both sides.
//
// A promise's end may give up the state's last owner, which frees it, so the
// mutex is let go of before that.
BridgeResult ObjCBridge::dispatchCxxFuture(Interpreter& interpreter, const void* which) {
    const auto& alias = *static_cast<const CxxSyncAlias*>(which);
    CxxSteps call(*this, interpreter);
    const uint32_t (&came)[4] = call.came;
    const bool on_state = alias.how & kOnState, at_exit = alias.how & kAtThreadExit;
    std::string why;
    auto word = [&](uint32_t at) { return memory_.read<uint32_t>(at); };
    auto bits = [&](uint32_t st) { return word(st + kStateBits); };
    auto mark = [&](uint32_t st, uint32_t more) { memory_.write<uint32_t>(st + kStateBits, bits(st) | more); };
    // A value, or an exception in its place. Only a value says it was
    // constructed: the state's own end destroys what does.
    auto satisfied = [&](uint32_t st) { return (bits(st) & kConstructed) || word(st + kStateException); };
    auto owners = [&](uint32_t st) { return reinterpret_cast<int32_t*>(memory_.host(st + kStateOwners)); };
    auto own = [&](uint32_t st) { __atomic_fetch_add(owners(st), 1, __ATOMIC_RELAXED); };
    // A state's own member through its table -- the guest's, when it derived
    // the state and overrides it. None, and nothing said, for the base's.
    auto overridden = [&](uint32_t st, uint32_t slot, bool* ran) {
        const uint32_t vptr = word(st), fn = vptr ? word(vptr + slot) : 0;
        *ran = fn && !Loader::isTrap(fn);
        return !*ran || callGuestPointer(fn, {st}, {}, nullptr, &why);
    };
    // The base's own end. What it was waited for with goes with it, and the
    // exception it holds loses an owner.
    auto endState = [&](uint32_t st, bool frees) {
        call.step("_pthread_cond_destroy", {st + kStateCv});
        call.step("_pthread_mutex_destroy", {st + kStateMutex});
        return call.libc("__ZNSt13exception_ptrD1Ev", {st + kStateException}, &why) &&
               (!frees || call.libc("_free", {st}, &why));
    };
    // `delete this`, which is what __on_zero_shared comes to.
    auto deleteState = [&](uint32_t st) {
        bool ran = false;
        return overridden(st, kDeletes, &ran) && (ran || endState(st, true));
    };
    // The last owner gone: __on_zero_shared.
    auto release = [&](uint32_t st) {
        if (__atomic_fetch_sub(owners(st), 1, __ATOMIC_ACQ_REL) != 0) return true;
        bool ran = false;
        return overridden(st, kOnZeroShared, &ran) && (ran || deleteState(st));
    };
    auto makeReady = [&](uint32_t st) {
        mark(st, kReady);
        call.wakeAll(st + kStateCv);
    };
    auto futureError = [&](uint32_t code) {
        BridgeSection section(*this);
        return libc_.holdFutureError(code, interpreter, *this, &why);
    };
    auto refuse = [&](uint32_t code) {
        const uint32_t error = futureError(code);
        return error ? call.thrown(error) : call.failed(why);
    };
    // The record of the thread this is: what std::thread filed under libc++'s
    // key, and nothing on a thread it did not start, where libc++ reads
    // through the null pointer and this does at once what it would have put
    // off.
    auto threadsRecord = [&]() -> uint32_t {
        if (!call.libc("__ZNSt3__119__thread_local_dataEv", {}, &why)) return 0;
        const uint32_t key = word(call.cpu.r[0]);
        return call.step("_pthread_getspecific", {key}) && call.cpu.r[0] ? word(call.cpu.r[0]) : 0;
    };
    auto keep = [&](uint32_t record, uint32_t list, uint32_t a, uint32_t b) {
        if (!call.libc("_malloc", {12}, &why) || !call.cpu.r[0]) return false;
        const uint32_t entry = call.cpu.r[0];
        memory_.write<uint32_t>(entry, 0);
        memory_.write<uint32_t>(entry + 4, a);
        memory_.write<uint32_t>(entry + 8, b);
        uint32_t at = record + list;
        while (const uint32_t next = word(at)) at = next;
        memory_.write<uint32_t>(at, entry);
        return true;
    };
    switch (alias.form) {
        case kFutAttach: {
            // A future over a state, and a promise's get_future, which is
            // that over its own.
            const uint32_t st = on_state ? came[1] : word(came[1]);
            if (!st) return refuse(kNoState);
            if (!call.lock(st + kStateMutex)) return call.again();
            const bool has_one = bits(st) & kFutureAttached;
            if (!has_one) {
                own(st);
                mark(st, kFutureAttached);
            }
            call.unlock(st + kStateMutex);
            if (has_one) return refuse(kFutureAlreadyRetrieved);
            memory_.write<uint32_t>(came[0], st);
            return call.done(came[0]);
        }
        case kFutSet: {
            const uint32_t st = on_state ? came[0] : word(came[0]);
            if (!st) return refuse(kNoState);
            const uint32_t record = at_exit ? threadsRecord() : 0;
            if (!call.lock(st + kStateMutex)) return call.again();
            if (!(alias.how & kReadyAlone)) {
                if (satisfied(st)) {
                    call.unlock(st + kStateMutex);
                    return refuse(kPromiseAlreadySatisfied);
                }
                // The exception_ptr by reference, copied in by its own
                // assignment so that its owner count moves.
                if (alias.how & kAnException)
                    call.libc("__ZNSt13exception_ptraSERKS_", {st + kStateException, came[1]}, &why);
                else
                    mark(st, kConstructed);
            }
            if (record && keep(record, kRecordStates, st, 0)) own(st);
            else makeReady(st);
            call.unlock(st + kStateMutex);
            return call.done();
        }
        case kFutPromiseEnd: {
            const uint32_t st = word(came[0]);
            if (!st) return call.done(came[0]);
            if (!call.lock(st + kStateMutex)) return call.again();
            // A future that waits for what will not come now is told so.
            if (!satisfied(st) && *owners(st) > 0) {
                memory_.write<uint32_t>(st + kStateException, futureError(kBrokenPromise));
                makeReady(st);
            }
            call.unlock(st + kStateMutex);
            memory_.write<uint32_t>(came[0], 0);
            return release(st) ? call.done(came[0]) : call.failed(why);
        }
        case kFutAssign: {
            // One shared_future from another, which may be itself.
            const uint32_t was = word(came[0]), st = word(came[1]);
            if (st) own(st);
            memory_.write<uint32_t>(came[0], st);
            return !was || release(was) ? call.done(came[0]) : call.failed(why);
        }
        case kFutLetGo: {
            const uint32_t st = word(came[0]);
            memory_.write<uint32_t>(came[0], 0);
            return !st || release(st) ? call.done(came[0]) : call.failed(why);
        }
        case kFutStateEnd:
            return (on_state ? deleteState(came[0]) : endState(came[0], alias.how & kFrees))
                       ? call.done(came[0])
                       : call.failed(why);
        case kFutSubWait:
        case kFutWait: {
            // __sub_wait's caller holds the lock already, and holds it again
            // when this returns.
            const bool held = alias.form == kFutSubWait;
            const uint32_t st = on_state ? came[0] : word(came[0]);
            if (!st) return call.done();
            const uint32_t mutex = held ? word(came[1]) : st + kStateMutex;
            if (!call.holdUntil(mutex, st + kStateCv, [&] { return (bits(st) & (kReady | kDeferred)) != 0; }, held))
                return call.again();
            call.setPhase(0);
            // Put off until somebody waits for it: done here, by the first.
            const bool put_off = !(bits(st) & kReady);
            if (put_off) memory_.write<uint32_t>(st + kStateBits, bits(st) & ~kDeferred);
            if (!held || put_off) call.unlock(mutex);
            if (put_off) {
                if (held) memory_.write<uint8_t>(came[1] + 4, 0);  // the unique_lock no longer owns it
                bool ran = false;
                if (!overridden(st, kExecute, &ran)) return call.failed(why);
            }
            if (!(alias.how & kAnException)) return call.done();
            // What it holds in a value's place is thrown, and a future that is
            // asked gives up the state first.
            const uint32_t exception = word(st + kStateException);
            if (exception) {
                BridgeSection section(*this);
                libc_.holdException(exception);
            }
            if (!on_state) {
                memory_.write<uint32_t>(came[0], 0);
                if (!release(st)) return call.failed(why);
            }
            return exception ? call.thrown(exception) : call.done();
        }
        case kExitTell: {
            // notify_all_at_thread_exit: the mutex is the thread's until then.
            // The free function takes it out of its unique_lock.
            const uint32_t cv = on_state ? came[1] : came[0], mutex = on_state ? came[2] : word(came[1]);
            const uint32_t record = !on_state ? threadsRecord() : came[0] ? word(came[0]) : 0;
            if (!on_state) {
                memory_.write<uint32_t>(came[1], 0);
                memory_.write<uint8_t>(came[1] + 4, 0);
            }
            if (!record || !keep(record, kRecordTells, cv, mutex)) {
                call.unlock(mutex);
                call.wakeAll(cv);
            }
            return call.done();
        }
        case kExitReady: {
            const uint32_t st = came[1], record = came[0] ? word(came[0]) : 0;
            if (record && keep(record, kRecordStates, st, 0)) {
                own(st);
                return call.done();
            }
            if (!call.lock(st + kStateMutex)) return call.again();
            makeReady(st);
            call.unlock(st + kStateMutex);
            return call.done();
        }
        case kExitNow: {
            // A __thread_struct's end: an entry at a time, each off its list
            // once it is done.
            const uint32_t record = word(came[0]);
            auto off = [&](uint32_t list) {
                const uint32_t entry = word(record + list);
                memory_.write<uint32_t>(record + list, word(entry));
                call.libc("_free", {entry}, &why);
            };
            while (const uint32_t entry = record ? word(record + kRecordTells) : 0) {
                const uint32_t cv = word(entry + 4), mutex = word(entry + 8);
                off(kRecordTells);
                call.unlock(mutex);
                call.wakeAll(cv);
            }
            while (const uint32_t entry = record ? word(record + kRecordStates) : 0) {
                const uint32_t st = word(entry + 4);
                if (!call.lock(st + kStateMutex)) return call.again();
                makeReady(st);
                call.unlock(st + kStateMutex);
                off(kRecordStates);
                if (!release(st)) return call.failed(why);
            }
            if (record) call.libc("_free", {record}, &why);
            memory_.write<uint32_t>(came[0], 0);
            if (alias.how & kFrees) call.libc("_free", {came[0]}, &why);
            return call.done(came[0]);
        }
        default:
            break;
    }
    return call.done();
}

// std::timed_mutex and std::recursive_timed_mutex: a mutex, a condition
// variable, and then whether it is held, or how often and by whom. And
// std::shared_timed_mutex: a mutex, two conditions and a word, its top bit a
// writer that is in or is waiting for the readers to leave, the rest the
// readers. The guest's own code does the timed half of each over these same
// fields (try_lock_until is a template), which is what fixes them.
BridgeResult ObjCBridge::dispatchCxxTimedMutex(Interpreter& interpreter, const void* which) {
    const auto& alias = *static_cast<const CxxSyncAlias*>(which);
    CxxSteps call(*this, interpreter);
    const uint32_t self = call.came[0];
    constexpr uint32_t kFirstCv = 44, kHeld = 72, kHolder = 76, kSecondCv = 72, kReaders = 100;
    constexpr uint32_t kWriter = 1u << 31, kMostReaders = ~kWriter;
    const bool recursive = alias.how & kRecursive, reader = alias.how & kReader;
    auto word = [&](uint32_t at) { return memory_.read<uint32_t>(at); };
    auto set = [&](uint32_t at, uint32_t v) { memory_.write<uint32_t>(at, v); };
    uint32_t me = 0;
    auto mayTake = [&] {
        if (recursive) return !word(self + kHeld) || word(self + kHolder) == me;
        return !memory_.read<uint8_t>(self + kHeld);
    };
    auto take = [&] {
        if (!recursive) return memory_.write<uint8_t>(self + kHeld, 1);
        set(self + kHeld, word(self + kHeld) + 1);
        set(self + kHolder, me);
    };
    if (recursive && (alias.form == kTimedLock || alias.form == kTimedTry)) {
        call.step("_pthread_self", {});
        me = call.cpu.r[0];
    }
    switch (alias.form) {
        case kTimedMake: {
            // Zero but for the signatures of the static initialisers.
            const bool shared = alias.how & kReader;
            memset(memory_.host(self), 0, shared ? kReaders + 4 : recursive ? kHolder + 4 : kHeld + 4);
            set(self, 0x32AAABA7u);              // _PTHREAD_MUTEX_SIG_init
            set(self + kFirstCv, 0x3CB0B1BBu);   // _PTHREAD_COND_SIG_init
            if (shared) set(self + kSecondCv, 0x3CB0B1BBu);
            return call.done(self);
        }
        case kTimedEnd:
            call.step("_pthread_cond_destroy", {self + kFirstCv});
            call.step("_pthread_mutex_destroy", {self});
            return call.done(self);
        case kTimedLock:
            if (!call.holdUntil(self, self + kFirstCv, mayTake)) return call.again();
            take();
            call.unlock(self);
            return call.done();
        case kTimedTry: {
            call.step("_pthread_mutex_trylock", {self});
            if (call.cpu.r[0]) return call.done(0);
            const bool mine = mayTake();
            if (mine) take();
            call.unlock(self);
            return call.done(mine);
        }
        case kTimedUnlock: {
            if (!call.lock(self)) return call.again();
            const uint32_t left = recursive ? word(self + kHeld) - 1 : 0;
            if (recursive) set(self + kHeld, left);
            else memory_.write<uint8_t>(self + kHeld, 0);
            if (!left) {
                if (recursive) set(self + kHolder, 0);
                call.wakeOne(self + kFirstCv);
            }
            call.unlock(self);
            return call.done();
        }
        case kSharedLock: {
            auto readers = [&] { return word(self + kReaders); };
            if (reader) {
                if (!call.holdUntil(self, self + kFirstCv, [&] { return readers() < kMostReaders; }))
                    return call.again();
                set(self + kReaders, readers() + 1);
            } else {
                // In as a writer first, which keeps new readers out, and then
                // until those inside have left.
                if (call.phase() < 3) {
                    if (!call.holdUntil(self, self + kFirstCv, [&] { return !(readers() & kWriter); }))
                        return call.again();
                    set(self + kReaders, readers() | kWriter);
                    call.setPhase(3);
                }
                if (!call.holdUntil(self, self + kSecondCv, [&] { return readers() == kWriter; }, 1))
                    return call.again();
            }
            call.unlock(self);
            return call.done();
        }
        case kSharedTry: {
            if (!call.lock(self)) return call.again();
            const uint32_t was = word(self + kReaders);
            const bool mine = reader ? was < kMostReaders : was == 0;
            if (mine) set(self + kReaders, reader ? was + 1 : kWriter);
            call.unlock(self);
            return call.done(mine);
        }
        case kSharedUnlock: {
            if (!call.lock(self)) return call.again();
            const uint32_t left = reader ? word(self + kReaders) - 1 : 0;
            set(self + kReaders, left);
            // The last reader lets the writer in that waits for it, and one
            // that made room at the top another reader.
            if (!reader) call.wakeAll(self + kFirstCv);
            else if (left == kWriter) call.wakeOne(self + kSecondCv);
            else if (left == kMostReaders - 1) call.wakeOne(self + kFirstCv);
            call.unlock(self);
            return call.done();
        }
        default:
            break;
    }
    return call.done();
}
