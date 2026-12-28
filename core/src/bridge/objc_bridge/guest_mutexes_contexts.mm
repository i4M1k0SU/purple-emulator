// Part of core/src/bridge/objc_bridge.mm: the guest's own mutexes, adopted contexts, and Mach thread control.
// ---- The guest's own mutual exclusion, as three operations on one table
//
// Ownership is by guest *context* and not by host thread, and that is the
// whole reason this is a table rather than a std::mutex per guest address. A
// context is not a host thread -- the harness drives several from one (m32run
// --gmutex) -- and a host mutex taken as one context and
// taken again as another on the same host thread is either self-deadlock
// (std::mutex) or a silent success (recursive_mutex) -- and the silent success
// is the worse of the two, because the emulator would then be certifying that
// two contexts are not both inside a section they are both inside. (Until
// 2026-12 the cooperative scheduler put two contexts on one host thread
// whenever it advanced a guest thread.)
//
// Every guest mutex is recursive here whatever the guest asked for, because
// pthread_mutexattr_settype is answered and ignored (see libc_bridge). A
// non-recursive mutex re-locked by its owner is undefined behaviour on real
// pthreads and deadlock in practice, so over-approximating in this direction
// costs a guest that relies on EDEADLK -- which is nothing -- and saves one
// that declared PTHREAD_MUTEX_RECURSIVE and means it.
// Where a guest address's slot starts. Guest mutex addresses are aligned and
// usually clustered -- a pool hands out neighbours -- so the low bits alone
// would put a whole pool in one probe window. One multiply and one shift.
static inline size_t guestMutexHome(uint32_t addr, size_t slots) {
    uint32_t h = addr * 0x9E3779B1u;
    h ^= h >> 16;
    return h & (slots - 1);
}

ObjCBridge::GuestMutex* ObjCBridge::guestMutexFind(uint32_t addr) {
    size_t i = guestMutexHome(addr, kGuestMutexSlots);
    for (size_t n = 0; n < kGuestMutexProbe; ++n) {
        // Acquire, so that the owner and depth of a slot claimed on another
        // host thread are visible to whoever just found it by its key.
        const uint32_t k = mutex_slots_[i].key.load(std::memory_order_acquire);
        if (k == addr) return &mutex_slots_[i];
        // An empty slot ends the probe: a claim never steps over one, so
        // there is nothing further along for this address. It may still be in
        // the overflow map, which only the locked form looks at -- answering
        // null here means "not one the fast path may have", which is exactly
        // right for both cases.
        if (k == 0) return nullptr;
        i = (i + 1) & (kGuestMutexSlots - 1);
    }
    return nullptr;
}

ObjCBridge::GuestMutex* ObjCBridge::guestMutexLookUp(uint32_t addr) {
    if (GuestMutex* m = guestMutexFind(addr)) return m;
    // Past here only once some address's probe window has been full, which no
    // app has yet managed -- so for every real session this is one relaxed
    // load and no lock at all. The flag exists so that the common answer costs
    // that and not an unordered_map::empty() another host thread may be
    // writing.
    if (!mutex_overflowed_.load(std::memory_order_acquire)) return nullptr;
    std::lock_guard<std::mutex> g(mutex_table_);
    auto it = mutex_overflow_.find(addr);
    return it == mutex_overflow_.end() ? nullptr : it->second.get();
}

// The type a mutex first seen at a lock was given by its static initialiser,
// which on Darwin is the signature word: PTHREAD_RECURSIVE_MUTEX_INITIALIZER
// and PTHREAD_ERRORCHECK_MUTEX_INITIALIZER write their own. Anything else --
// PTHREAD_MUTEX_INITIALIZER, or a mutex pthread_mutex_init set up, which
// records its own type over this -- is the normal one.
uint8_t ObjCBridge::staticMutexKind(uint32_t addr) const {
    if (!memory_.isMapped(addr) || memory_.regionEnd(addr) < static_cast<uint64_t>(addr) + 4) return 0;
    const uint32_t sig = memory_.read<uint32_t>(addr);
    return sig == 0x32AAABA2u ? 2 : sig == 0x32AAABA1u ? 1 : 0;
}

ObjCBridge::GuestMutex* ObjCBridge::guestMutexMakeLocked(uint32_t addr) {
    size_t i = guestMutexHome(addr, kGuestMutexSlots);
    for (size_t n = 0; n < kGuestMutexProbe; ++n) {
        const uint32_t k = mutex_slots_[i].key.load(std::memory_order_relaxed);
        if (k == addr) return &mutex_slots_[i];
        if (k == 0) {
            mutex_slots_[i].kind.store(staticMutexKind(addr), std::memory_order_relaxed);
            // Release, to pair with the acquire in the lock-free probe: the
            // slot is zeroed before it is keyed, and the key is what
            // publishes that.
            mutex_slots_[i].key.store(addr, std::memory_order_release);
            return &mutex_slots_[i];
        }
        i = (i + 1) & (kGuestMutexSlots - 1);
    }
    // Sixteen taken slots in a row on this address's window. Never seen: the
    // apps in tests/ touch a few dozen mutexes between them against four
    // thousand slots. Kept because the alternative -- sharing a slot with
    // another address -- would make two unrelated guest mutexes exclude each
    // other, which is a deadlock the guest cannot be blamed for.
    std::unique_ptr<GuestMutex>& slot = mutex_overflow_[addr];
    if (!slot) {
        slot = std::make_unique<GuestMutex>();
        slot->kind.store(staticMutexKind(addr), std::memory_order_relaxed);
        slot->key.store(addr, std::memory_order_relaxed);
        // Published after the entry is built, so that a reader which sees the
        // flag sees a map it can look in.
        mutex_overflowed_.store(true, std::memory_order_release);
        if (mutex_overflow_.size() <= 4) {
            NSLog(@"ios32: guest mutex %#x did not fit the fast table; %zu "
                  @"now take the slow path", addr, mutex_overflow_.size());
        }
    }
    return slot.get();
}

ObjCBridge::GuestMutex* ObjCBridge::guestMutexMake(uint32_t addr) {
    std::lock_guard<std::mutex> g(mutex_table_);
    return guestMutexMakeLocked(addr);
}

// The one way ownership is ever taken, on every path. Sequentially consistent
// on the compare-and-swap because a release on another host thread clears
// `owner` and then reads mutex_sleepers_, and this is the other half of that
// pair -- see mutex_sleepers_ for the argument.
uint32_t ObjCBridge::takeGuestMutexSlot(GuestMutex& m, uint32_t self) {
    uint32_t free_ = 0;
    if (m.owner.compare_exchange_strong(free_, self, std::memory_order_seq_cst,
                                        std::memory_order_seq_cst)) {
        m.depth.store(1, std::memory_order_relaxed);
        return 1;
    }
    if (free_ != self) return 0;
    // Recursive. Only the owner is here, so a plain load and store would do;
    // fetch_add costs the same and is honest about the one case the emulator
    // cannot rule out -- a framework callback on a host thread of its own is
    // answered with the *main* context's identity, so two host threads can
    // both be "self". The guest turn is what keeps them apart (see
    // offerGuestTurn); this at least is not a torn word if it ever fails to.
    return m.depth.fetch_add(1, std::memory_order_relaxed) + 1;
}

// A context about to wait on mutex_free_, for as long as this lives.
//
// The count has to be raised before the first time the wait's predicate looks
// at the mutex and lowered after the last, because a releaser reads it *after*
// clearing the owner and this is the other half of that pair -- see
// mutex_sleepers_ for the argument. Wrapped in a scope rather than written as
// two statements because there are two of these waits and one of them is a
// loop with several ways out.
class MutexSleeper {
public:
    explicit MutexSleeper(std::atomic<uint32_t>& n) : n_(n) {
        n_.fetch_add(1, std::memory_order_seq_cst);
    }
    ~MutexSleeper() { n_.fetch_sub(1, std::memory_order_seq_cst); }
    MutexSleeper(const MutexSleeper&) = delete;
    MutexSleeper& operator=(const MutexSleeper&) = delete;

private:
    std::atomic<uint32_t>& n_;
};

// The same shape for the address a context is blocked on: written while it
// waits and cleared however the wait ends. See ObjCBridge::contextWaitingFor,
// which is the only reader and asks from another host thread.
class MutexWaiting {
public:
    MutexWaiting(LockCount& cell, uint32_t addr) : cell_(cell) {
        cell_.store(addr, std::memory_order_seq_cst);
    }
    ~MutexWaiting() { cell_.store(0, std::memory_order_seq_cst); }
    MutexWaiting(const MutexWaiting&) = delete;
    MutexWaiting& operator=(const MutexWaiting&) = delete;

private:
    LockCount& cell_;
};

void ObjCBridge::guestMutexFreed() {
    // Taken and dropped rather than held across the release above. What it
    // has to exclude is a waiter caught between its predicate answering "not
    // free" and its going to sleep -- a window it spends holding this very
    // lock -- and taking the lock here waits that window out. Notified
    // outside it so that the thread this wakes does not find the lock still
    // ours. See mutex_sleepers_ for why the load is what decides.
    if (mutex_sleepers_.load(std::memory_order_seq_cst)) {
        { std::lock_guard<std::mutex> g(mutex_table_); }
        mutex_free_.notify_all();
    }
    // And the parked hosted threads. A guest thread that could not have the
    // mutex on a path that parks -- a cond wait re-acquiring, a section
    // reached from inside compiled code -- is asleep on the park slice rather
    // than on the variable above, and this is the one release worth telling
    // it about. Missing it costs one kParkSlice and never a hang, which is
    // why this half needs no ordering; see parkHostedThread.
    //
    // Only when a park a release can end is under way. A thread asleep, or
    // waiting for a signal or on a semaphore, has nothing to learn from this
    // and is not woken for it; see parked_for_release_.
    if ((parkWakeOn() ? parked_for_release_ : parked_now_).load(std::memory_order_relaxed))
        wakeParkedThreads();
}

uint32_t ObjCBridge::correctHeldCount(uint32_t self, LockCount& n) {
    const uint32_t said = n.load(std::memory_order_relaxed);
    if (!said || !mutex_slots_) return said;
    // Once a second, not once an offer.
    //
    // This was written on the theory that the count leaks -- its two halves
    // resolve which counter to touch through current_thread_ rather than
    // through the owner identity the mutex is recorded under, so a pair that
    // straddles a change of context would land on two counters and never come
    // down. The theory was wrong: over a launch the scan counted 14 against a
    // claimed 14, with nothing in the overflow map, and corrected nothing.
    // il2cpp really does hold a dozen of its own mutexes continuously.
    //
    // It stays because the failure it looks for is silent and permanent -- a
    // hint that only grows refuses every offer for the rest of the run -- and
    // it is now cheap enough to be free: 4,096 relaxed loads a second.
    const double now = CFAbsoluteTimeGetCurrent();
    if (now - held_count_checked_ < 1.0) return said;
    held_count_checked_ = now;
    // Every slot, because a mutex is found by its address and this is the
    // other question: which of them does this context own. 4096 relaxed loads
    // once every four milliseconds, against a hint that otherwise stays wrong
    // for the rest of the run.
    uint32_t real = 0;
    for (size_t i = 0; i < kGuestMutexSlots; ++i) {
        if (mutex_slots_[i].key.load(std::memory_order_relaxed) &&
            mutex_slots_[i].owner.load(std::memory_order_relaxed) == self)
            ++real;
    }
    // The overflow map is only reachable under the table lock, which this is
    // not holding. Undercounting there would let a real holder be offered
    // aside, so a context with anything in it is left alone -- the map is
    // empty for every app measured so far, and past a full probe window this
    // side has larger problems than a latency hint.
    held_count_last_real_ = real;
    held_count_last_said_ = said;
    held_count_overflow_ = static_cast<uint32_t>(mutex_overflow_.size());
    if (!mutex_overflow_.empty()) return said;
    // A shared read hold is counted like an owner's and owns no slot, so the
    // scan cannot see it; the same rule as the overflow map.
    if (rw_shared_.load(std::memory_order_relaxed)) return said;
    if (real == said) return said;
    ++held_count_corrections_;
    held_count_corrected_by_ += said > real ? said - real : real - said;
    n.store(real, std::memory_order_relaxed);
    return real;
}

void ObjCBridge::dropHeldCount(std::atomic<uint32_t>& n) {
    uint32_t v = n.load(std::memory_order_relaxed);
    while (v && !n.compare_exchange_weak(v, v - 1, std::memory_order_relaxed,
                                         std::memory_order_relaxed)) {
    }
}

uint32_t ObjCBridge::takeGuestMutex(uint32_t addr, uint32_t self) {
    GuestMutex* m = guestMutexFind(addr);
    if (!m) m = guestMutexMake(addr);
    return takeGuestMutexSlot(*m, self);
}

bool ObjCBridge::dropGuestMutex(uint32_t addr, uint32_t self) {
    // Unlocks that do not pair with a tracked lock are tolerated: the guest
    // ran before this table existed, and CRI unlocks defensively. An address
    // with no record has never been locked, so there is nothing to give back
    // -- and no record is made for it, or a defensive unlock would fill the
    // table.
    GuestMutex* m = guestMutexLookUp(addr);
    if (!m) return false;
    if (m->owner.load(std::memory_order_relaxed) != self) return false;
    const uint32_t d = m->depth.load(std::memory_order_relaxed);
    if (d > 1) {
        m->depth.store(d - 1, std::memory_order_relaxed);
        return false;
    }
    m->depth.store(0, std::memory_order_relaxed);
    // Compare-and-swap rather than a store, so that a takeover which moved
    // this mutex out from under us between the load above and here is not
    // undone. That is the behaviour the map had for free: a takeover wrote
    // `owner` under the table and the real owner's unlock then found
    // `owner != self` and was refused.
    uint32_t mine = self;
    if (!m->owner.compare_exchange_strong(mine, 0, std::memory_order_seq_cst,
                                          std::memory_order_relaxed)) {
        return false;
    }
    // notify_all rather than notify_one: the waiters are on one condition
    // variable for every guest mutex in the process, so the one thread a
    // notify_one picks is very likely waiting for a different address and the
    // release would be lost. See guestMutexFreed for the rest.
    guestMutexFreed();
    return true;
}

// An rwlock's read side, which the table above otherwise answers as a mutex.
//
// That was argued to cost nothing, because two contexts never run guest code
// at the same moment and so never sit inside one section together for a
// shared lock to be shared for. It does cost something when a reader *waits*
// inside its section. Titanium's TiViewProxy keeps its children under a
// pthread_rwlock: its JavaScript thread read-locks one, then asks the main
// thread to run a block and waits for it, and that block's own -children
// read-locks the same lock. Two readers, which a device lets in together; as a
// mutex, the main thread waits for the reader that is waiting for it, for good.
//
// So a context asking to read an rwlock whose owner holds it for reading is
// let in beside it, counted in rw_readers_. A writer still waits for the
// owner, and when the owner's last hold goes while others are still reading,
// the lock passes to one of them instead of coming free under the rest.
uint32_t ObjCBridge::shareGuestRead(uint32_t addr, uint32_t self) {
    GuestMutex* m = guestMutexLookUp(addr);
    if (!m) return 0;
    std::lock_guard<std::mutex> g(mutex_table_);
    const uint32_t owner = m->owner.load(std::memory_order_seq_cst);
    if (!owner || owner == self || !m->reading.load(std::memory_order_relaxed))
        return 0;
    uint32_t& n = rw_readers_[addr][self];
    if (n == 0) rw_shared_.fetch_add(1, std::memory_order_relaxed);
    m->sharers.fetch_add(1, std::memory_order_relaxed);
    return ++n;
}

bool ObjCBridge::releaseGuestRead(uint32_t addr, uint32_t self,
                                  std::atomic<uint32_t>& held) {
    GuestMutex* m = guestMutexLookUp(addr);
    if (!m) return false;
    std::lock_guard<std::mutex> g(mutex_table_);
    auto it = rw_readers_.find(addr);
    if (it == rw_readers_.end()) return false;
    auto mine = it->second.find(self);
    if (mine != it->second.end()) {
        // One of the shared holds.
        m->sharers.fetch_sub(1, std::memory_order_relaxed);
        if (--mine->second == 0) {
            it->second.erase(mine);
            rw_shared_.fetch_sub(1, std::memory_order_relaxed);
            dropHeldCount(held);
        }
        if (it->second.empty()) rw_readers_.erase(it);
        return true;
    }
    // The owner's last hold with readers still inside: theirs now. The reader
    // keeps the held count its share gave it, which is the one an owner has.
    if (m->owner.load(std::memory_order_relaxed) != self ||
        m->depth.load(std::memory_order_relaxed) > 1 || it->second.empty())
        return false;
    auto next = it->second.begin();
    const uint32_t reader = next->first, holds = next->second;
    it->second.erase(next);
    if (it->second.empty()) rw_readers_.erase(it);
    rw_shared_.fetch_sub(1, std::memory_order_relaxed);
    m->sharers.fetch_sub(holds, std::memory_order_relaxed);
    m->depth.store(holds, std::memory_order_relaxed);
    m->owner.store(reader, std::memory_order_seq_cst);
    dropHeldCount(held);
    return true;
}

// An unlock from a context that does not hold the mutex.
//
// A default pthread mutex on Darwin is PTHREAD_MUTEX_NORMAL, and libpthread
// checks the caller against the owner only for the error-checking and
// recursive types: a normal one is released by whoever unlocks it. Code of
// this era leans on that. Marmalade's loader thread asks the main thread to
// run a function with -performSelectorOnMainThread:...waitUntilDone:YES, the
// function locks one of the engine's mutexes on the main thread, and the
// loader unlocks it once the call has come back. Refused here, the mutex
// stayed the main context's for good, and the loader's next lock waited for it
// for ever, and no frame was ever drawn.
//
// Only for the normal type, and only where the holder is at depth one: a
// recursive or error-checking mutex is owner-checked, and a deeper hold is a
// recursive one in use whatever its attributes said. Those unlocks are refused
// as libpthread refuses them.
uint32_t ObjCBridge::dropGuestMutexHeldElsewhere(uint32_t addr, uint32_t self) {
    GuestMutex* m = guestMutexLookUp(addr);
    if (!m) return 0;
    uint32_t owner = m->owner.load(std::memory_order_relaxed);
    if (!owner || owner == self) return 0;
    // Except the unlock still owed by a holder the main context took the
    // section over from, which is refused once, as it always was.
    if (m->taken_over.exchange(0, std::memory_order_relaxed)) return 0;
    // And a mutex of one of the owner-checked types, as libpthread refuses it.
    if (m->kind.load(std::memory_order_relaxed) != 0) return 0;
    if (m->depth.load(std::memory_order_relaxed) != 1) return 0;
    m->depth.store(0, std::memory_order_relaxed);
    const uint32_t was = owner;
    if (!m->owner.compare_exchange_strong(owner, 0, std::memory_order_seq_cst,
                                          std::memory_order_relaxed)) {
        // Taken over or handed on in between: whoever has it now has it at
        // depth one, which is what the cleared depth was.
        m->depth.store(1, std::memory_order_relaxed);
        return 0;
    }
    guestMutexFreed();
    return was;
}

// Whether the guest mutex at `addr` is held by a guest thread that is running
// on a host thread of its own. The one question that decides whether the main
// context may wait for it instead of taking it over; see branch (3a).
//
// Both tables, in the one order this file ever takes them: the bridge (held by
// the caller, which is inside dispatch) and then mutex_table_.
bool ObjCBridge::mutexHeldByHostedThread(uint32_t addr) {
    const uint32_t owner = guestMutexOwner(addr);
    if (!owner) return false;
    const GuestThread* t = threadForIdentity(owner);
    if (!t) return false;
    // An adopted slot is the same fact under a different name: a host thread
    // the bridge does not own is inside this context right now, so the holder
    // will reach its unlock on a core of its own and waiting for it is right.
    // Its `done` is set for a different reason -- it tells the pump there is
    // no start routine here to advance -- so the test below must not be
    // applied to it. See adoptGuestContext, and GuestThread::adopted.
    //
    // This was the whole cost of giving framework callbacks an identity, and
    // it did not show up until they had one. Measured on a guest's launch, on
    // the simulator: with the identity and without this, the main context found
    // a mutex genuinely held by a callback -- which is the point -- decided
    // nobody with a core of its own held it, fell through to the retry loop
    // of branch (3), spun out its second and **took the section over**. Two contexts inside one
    // critical section, and the app died in a block CoreFoundation was calling
    // for it a moment later. With this line the same launch reaches the title
    // screen.
    if (t->adopted) return true;
    return t->hosted && !t->done;
}

uint32_t ObjCBridge::guestMutexOwner(uint32_t addr) {
    // One acquire load now that ownership lives in an atomic. The answer was
    // never more than a snapshot -- the owner may let go in the next
    // instruction -- so the table lock this used to take bought nothing but
    // the read itself, which the atomic gives.
    GuestMutex* m = guestMutexLookUp(addr);
    return m ? m->owner.load(std::memory_order_acquire) : 0;
}

size_t ObjCBridge::guestThreadRoom() const {
    // Written to mirror createThread's own arithmetic rather than to describe
    // it: an answer that is only nearly the same is a diagnostic that is wrong
    // exactly when it matters. Two supplies -- a finished slot of this pool,
    // which is reused, and an unused row of the table -- against one bound.
    size_t live = 0, reusable = 0;
    for (const GuestThread& t : threads_) {
        // A body's context lent out of this room is one of the guest's
        // threads for as long as it is inside. See of_guest_room.
        if (t.adopted) {
            if (t.of_guest_room) ++live;
            continue;
        }
        if (t.done) ++reusable; else ++live;
    }
    const size_t bound = kMaxGuestThreads > live ? kMaxGuestThreads - live : 0;
    const size_t table = kMaxGuestThreads + kMaxAdoptedContexts;
    const size_t supply =
        reusable + (table > threads_.size() ? table - threads_.size() : 0);
    return std::min(bound, supply);
}

size_t ObjCBridge::adoptedContextRoom() const {
    size_t live = 0;
    for (const GuestThread& t : threads_) {
        if (t.adopted && !t.of_guest_room) ++live;
    }
    return live >= kMaxAdoptedContexts ? 0 : kMaxAdoptedContexts - live;
}

uint32_t ObjCBridge::adoptGuestContext(bool body) {
    // threads_ and the object arena are bridge state, and the whole point of
    // this call is that it is made from a host thread the bridge has never
    // seen. It is also where that thread's alternate signal stack comes from,
    // which enterBridge arms at the outermost take.
    BridgeSection section(*this);
    // A slot with nothing in it but an identity. `done` keeps the pump off it
    // -- there is no start routine to run and the interpreter belongs to the
    // host thread, not to us -- and `adopted` keeps createThread from handing
    // the same slot to a real pthread_create, which recycles on `done` alone.
    size_t slot = threads_.size();
    // The same arithmetic the other way round: adopted slots are this pool's
    // and every other live slot is the guest's. See kMaxAdoptedContexts.
    size_t live = 0, guests = 0;
    for (size_t i = 0; i < threads_.size(); ++i) {
        if (threads_[i].adopted) {
            if (threads_[i].of_guest_room) ++guests; else ++live;
            continue;
        }
        if (!threads_[i].done) ++guests;
        if (slot == threads_.size() && threads_[i].done &&
            &threads_[i] != current_thread_) {
            slot = i;
        }
    }
    // The pool is full. A callback goes without, and runs as the main
    // context for the length of its entry, which is short. A thread's body
    // does not, where the guest's own threads have room: it is one of them
    // -- the guest started it, and on a device it has a pthread_self no
    // other thread has -- and it is inside for as long as the thread lives.
    // Nine images loaded on nine detached threads were eight contexts and a
    // ninth that was the main one: its [EAGLContext setCurrentContext:nil]
    // at the end of its load took the main thread's context away, and every
    // frame after it was drawn with none. Counted against the guest's
    // bound, not the pool's, and never into the last of that bound: see
    // kThreadBodyReserve.
    bool lent = false;
    if (live >= kMaxAdoptedContexts) {
        if (!body || guests + kThreadBodyReserve >= kMaxGuestThreads) return 0;
        lent = true;
    }
    if (slot == threads_.size()) {
        if (threads_.size() >= kMaxGuestThreads + kMaxAdoptedContexts) return 0;
        threads_.push_back(GuestThread{});
    }
    GuestThread& t = threads_[slot];
    // The slot's last thread may still own its pthread_t, as where
    // createThread takes a slot: the context adopted here is then given
    // another, and it is nobody's to join. An identity that is kept is kept
    // as it was.
    uint32_t port = 0;
    bool kept = false;
    t.identity = pthreadForSlot(&t, &port, &kept);
    t.port = port;
    t.joinable = false;
    t.cancel_asked.store(0, std::memory_order_relaxed);
    t.cancel_state = kCancelEnabled;
    t.cancel_type = kCancelDeferred;
    t.joining = 0;
    t.joining_run = 0;
    // A new occupant, as a thread createThread puts here is: a block that
    // went out on the slot's last thread is not out on this one.
    t.run = nextThreadRun();
    t.done = true;
    t.adopted = true;
    // The host thread that lent itself, for the CPU census.
    pthread_threadid_np(nullptr, &t.host_thread);
    t.thread_body = false;
    t.of_guest_room = lent;
    t.locks_saved = 0;
    t.locks_held.store(0, std::memory_order_relaxed);
    t.stops_asked.store(0, std::memory_order_relaxed);
    t.wait_cond = t.wait_sem = t.wait_mutex = t.wait_mutex_depth = 0;
    t.last_cond = 0;
    t.wait_block = 0;
    t.wait_block_deadline = 0.0;
    // A context lent to a callback is not the thread that named itself last
    // time the slot was lent.
    t.name.clear();
    // And nothing of the scheduling the slot's last occupant was given.
    t.sched_policy = 1;
    t.sched_priority = 31;
    t.rt_strikes = 0;
    t.rt_written_off = false;
    t.rt_waiting.store(0, std::memory_order_relaxed);
    current_thread_ = &t;
    own_host_thread_ = true;
    return t.identity;
}

bool ObjCBridge::adoptCallbackContext(bool body) {
    if (adoptGuestContext(body)) {
        callback_adoptions_.fetch_add(1, std::memory_order_relaxed);
        if (current_thread_->of_guest_room)
            callback_adoptions_lent_.fetch_add(1, std::memory_order_relaxed);
        return true;
    }
    // Every slot live. Reported rather than warned about: the fallback is
    // exactly the behaviour this whole change replaces, so a run with a
    // non-zero here is a run whose guarantee has holes in it, and the count
    // is how many.
    callback_adoptions_full_.fetch_add(1, std::memory_order_relaxed);
    return false;
}

void ObjCBridge::markThreadBody() {
    if (GuestThread* t = current_thread_)
        if (t->adopted) t->thread_body = true;
}

void ObjCBridge::releaseGuestContext() {
    BridgeSection section(*this);
    if (GuestThread* t = current_thread_) {
        t->adopted = false;
        t->host_thread = 0;
        t->thread_body = false;
        t->of_guest_room = false;
        if (rt_threads_.load(std::memory_order_relaxed)) rtCount();
    }
    current_thread_ = nullptr;
    own_host_thread_ = false;
    // Gone, to a context that was waiting for it to stop.
    rtNoteEvent();
}

ObjCBridge::GuestThread* ObjCBridge::threadForIdentity(uint32_t id) {
    if (!id) return nullptr;
    for (GuestThread& t : threads_) {
        if (t.identity == id) return &t;
    }
    return nullptr;
}

ObjCBridge::GuestThread* ObjCBridge::threadForPort(uint32_t port) {
    if (!port) return nullptr;
    for (GuestThread& t : threads_) {
        if (t.port == port) return &t;
    }
    return nullptr;
}

ObjCBridge::NamedThread ObjCBridge::threadNamed(uint32_t pthread) {
    if (!pthread) return NamedThread::kNone;
    if (pthread == main_identity_) return NamedThread::kRunning;
    if (const GuestThread* t = threadForIdentity(pthread)) {
        if (t->adopted || !t->done) return NamedThread::kRunning;
        return t->joinable ? NamedThread::kEnded : NamedThread::kNone;
    }
    return ended_unjoined_.count(pthread) ? NamedThread::kEnded : NamedThread::kNone;
}

uint32_t ObjCBridge::machThreadPortOf(uint32_t pthread) {
    if (!pthread) return 0;
    if (pthread == main_identity_) return main_identity_;
    if (const GuestThread* t = threadForIdentity(pthread)) return t->port;
    const auto ended = ended_unjoined_.find(pthread);
    return ended == ended_unjoined_.end() ? 0 : ended->second.port;
}

uint32_t ObjCBridge::pthreadOfMachPort(uint32_t port) {
    if (!port) return 0;
    if (port == main_identity_) return main_identity_;
    const GuestThread* t = threadForPort(port);
    return t ? t->identity : 0;
}

uint32_t ObjCBridge::pthreadForSlot(const GuestThread* was, uint32_t* port, bool* kept) {
    *kept = false;
    *port = was ? was->port : 0;
    uint32_t last = was ? was->identity : 0;
    // Owed a join: the pthread_t stays that thread's, with what a join of it
    // is to be answered, and the slot's next occupant is another thread
    // with another pthread_t.
    if (last && was->joinable && was->done) {
        ended_unjoined_[last] = EndedRun{was->run, was->exit_value, was->port};
        last = 0;
        // Past the bound the oldest goes, by its run; see kMaxEndedUnjoined.
        if (ended_unjoined_.size() > kMaxEndedUnjoined) {
            auto oldest = ended_unjoined_.begin();
            for (auto it = ended_unjoined_.begin(); it != ended_unjoined_.end(); ++it) {
                if (it->second.run < oldest->second.run) oldest = it;
            }
            static uint32_t said = 0;
            if (++said <= 4) {
                NSLog(@"ios32: %zu threads have ended unjoined and undetached; the "
                      @"oldest, pthread_t %#x, is forgotten",
                      ended_unjoined_.size(), oldest->first);
            }
            releaseEndedUnjoined(oldest);
        }
    }
    if (last) {
        *kept = true;
        return last;
    }
    // The slot's own port first, so that the two are one number again as
    // soon as they can be; then a block nothing names; then a new one.
    uint32_t id = 0;
    if (*port && !ended_unjoined_.count(*port)) {
        id = *port;
    } else if (!spare_identities_.empty()) {
        id = spare_identities_.back();
        spare_identities_.pop_back();
    } else {
        id = allocGuest(kThreadIdentitySize);
    }
    if (id) {
        libc_.forgetThreadLocals(id);
        clearIdentity(id);
    }
    if (!*port) *port = id;
    return id;
}

void ObjCBridge::releaseEndedUnjoined(std::map<uint32_t, EndedRun>::iterator it) {
    // A slot's port waits for its slot to want it; any other block is
    // anybody's.
    if (it->first != it->second.port) spare_identities_.push_back(it->first);
    ended_unjoined_.erase(it);
}

bool ObjCBridge::takeEndedUnjoined(uint32_t pthread, uint32_t* exit_value) {
    const auto it = ended_unjoined_.find(pthread);
    if (it == ended_unjoined_.end()) return false;
    *exit_value = it->second.exit_value;
    releaseEndedUnjoined(it);
    return true;
}

// See the header. The main context is asked for by name rather than left to
// threadForIdentity's null, because null is also what an identity the guest
// made up answers -- and reporting a stranger's wait as the main context's
// would be a cycle nobody is in.
uint32_t ObjCBridge::contextWaitingFor(uint32_t identity) {
    if (!identity) return 0;
    if (identity == main_identity_) {
        return main_waits_for_.load(std::memory_order_relaxed);
    }
    GuestThread* t = threadForIdentity(identity);
    return t ? t->waits_for.load(std::memory_order_relaxed) : 0;
}

std::vector<uint32_t> ObjCBridge::machThreadPorts() {
    // The main context first and then the slots in order, and the order is the
    // point: it must not depend on who is asking.
    //
    // It did. The caller was put at the front, which seemed a kindness to a
    // collector skipping itself and is in fact a list that changes shape with
    // every caller. A stop-the-world reads this list, suspends what is in it,
    // reads it again and starts over if it changed -- so a list that never
    // reads the same way twice is a loop with no way out, and that is where
    // a guest sat: 53 million bridge calls inside one callback, the same six
    // guest frames every time, lock and unlock and lock again.
    std::vector<uint32_t> out;
    if (main_identity_) out.push_back(main_identity_);
    for (GuestThread& t : threads_) {
        if (!t.port || t.done || !t.started) continue;
        if (t.port == main_identity_) continue;
        out.push_back(t.port);
    }
    return out;
}

// The main context, standing still inside the bridge for as long as an object
// of this lives.
//
// describeMachThreadPort calls the main context "running" unless it has
// reached a park point, and a context whose registers cannot be read is a
// context a collector answers with abort(). It says the right thing about a
// guest *thread* already -- "a context sitting on a condition variable, a
// semaphore, a guest mutex or a sleep is not executing, and its registers are
// the ones it stopped with" -- and the main context waiting for a guest mutex
// is exactly that: stopped at the trap that brought it in, holding neither the
// bridge nor the turn, with a register file that does not move.
//
// One report from the phone has the whole chain in one run of its log: a guest
// thread is inside GC_stop_world at _thread_suspend; the main context is five
// seconds into waiting for the Mono lock that thread holds; the stop asked of
// the main context is withdrawn because it "did not reach a trap in 2.00 s";
// thread_get_state is refused for it, "names the main context, running"; and
// the next line is `guest called abort` out of Boehm.
//
// A stop asked for while the wait is on is honoured to its end rather than
// dropped at the moment the mutex comes free: the collector is reading these
// registers and the guest must not move under it.
class MainParked {
public:
    MainParked(ObjCBridge& b, Interpreter& i) : b_(b), i_(i) {
        if (on_) b_.holdMainStill(i_, true);
    }
    ~MainParked() {
        if (on_) b_.holdMainStill(i_, false);
    }
    MainParked(const MainParked&) = delete;
    MainParked& operator=(const MainParked&) = delete;

private:
    ObjCBridge& b_;
    Interpreter& i_;
    // Off with the Mach answers off, which is where nothing reads these.
    const bool on_ = machThreadsHonest();
};

// See MainParked, which is the only caller.
void ObjCBridge::holdMainStill(Interpreter& interpreter, bool still) {
    if (still) {
        main_parked_interpreter_.store(&interpreter, std::memory_order_release);
        return;
    }
    // A stop asked for while the wait was on is honoured to its end rather
    // than dropped at the moment the wait finishes: the collector is reading
    // these registers and the guest must not move under it.
    if (main_suspends_.load(std::memory_order_acquire) > 0) {
        parkMainContext(interpreter);
    }
    main_parked_interpreter_.store(nullptr, std::memory_order_release);
}

void ObjCBridge::parkMainContext(Interpreter& interpreter) {
    // Whatever the guest is holding, which is the second answer this had.
    //
    // The first was "only with nothing held", written against a livelock: a
    // park with a guest mutex still in hand is a stop that can block the
    // thread that asked for it, and the only way out of that seemed to be a
    // deadline -- which turns the deadlock into a livelock, a collector
    // suspending, the deadline letting the thread go, the collector finding it
    // running and suspending again, round and round. Two Unity games both sat
    // there, tens of millions of bridge calls inside one callback, in and out
    // of _pthread_mutex_unlock.
    //
    // Holding nothing removed the reason for the deadline, and it also removed
    // the stop. The main context of a Unity game holds thirteen guest mutexes
    // for as long as it is inside the engine's main loop -- measured: "the main
    // context holds 13 now", deepest 21, for every heartbeat of a run -- so a
    // rule of "park only with nothing held" is a rule of never parking, and a
    // collector that cannot stop the main thread is a collector that aborts.
    //
    // What made the livelock was not the lock, it was the loop above it.
    // thread_info was refused then, so Boehm never recorded which threads it
    // had stopped and went round the list again for ever. It is answered now,
    // and the retry is bounded by the thread list -- which stops depending on
    // who asks. So the stop is honoured here whatever is held, which is what
    // the real one does: thread_suspend stops a thread where it stands, mutex
    // in hand or not, and the collector between the stop and the resume marks
    // memory and takes nothing.
    //
    // The backstop is not the deadline that caused the livelock: it is far
    // longer than a collection and it exists for the case where the thread
    // that asked for the stop dies before it can lift it -- which is exactly
    // what a guest's preload thread can do. Without it, one abort in the
    // guest would park the main thread of the host for ever.
    //
    // So it is the asker's absence that is timed, and not the stop. "Far
    // longer than a collection" is a promise about a wall clock that guest
    // code does not run by: a collection that is still marking when the five
    // seconds are up -- a large heap, a host with three simulators on it --
    // would have its threads let go under it, and they would write into the
    // heap it is walking. While the context that asked is still at work the
    // deadline moves with it; see stopAskerAtWork.
    //
    // With a ceiling, here and not in a guest thread's park, because this is
    // the host's main thread and the launcher is behind it: an asker that
    // runs for ever with the main context stopped is a session nobody could
    // leave. Twelve times the bound, a minute, is not a collection.
    const double longest = longestStop();
    constexpr double kCeilingBounds = 12.0;
    const double began = CFAbsoluteTimeGetCurrent();
    double until = began + longest;
    main_parked_interpreter_.store(&interpreter, std::memory_order_release);
    while (main_suspends_.load(std::memory_order_acquire) > 0) {
        const double now = CFAbsoluteTimeGetCurrent();
        const bool asker_at_work =
            stopAskerAtWork(main_stopped_by_.load(std::memory_order_acquire));
        if (asker_at_work) until = now + longest;
        if (now >= until || now >= began + kCeilingBounds * longest) {
            // Said every time, because it is rare by construction and because
            // a run with any of these in it is a run whose stops were not the
            // stops the guest asked for.
            const uint32_t left = main_suspends_.load(std::memory_order_acquire);
            NSLog(@"ios32: the main context was stopped for %.1f s and let "
                  @"itself go; %u stop(s) were still outstanding%s",
                  now - began, left,
                  !stopBoundIsTheAskers() ? ""
                  : asker_at_work ? ", and the context that asked was still at work"
                                  : ", and the context that asked was not there to lift them");
            main_suspends_.store(0, std::memory_order_release);
            const uint32_t who = main_stopped_by_.exchange(0, std::memory_order_acq_rel);
            for (uint32_t i = 0; i < left; ++i) stopLifted(who);
            break;
        }
        std::this_thread::sleep_for(std::chrono::microseconds(200));
    }
    main_parked_interpreter_.store(nullptr, std::memory_order_release);
}

double ObjCBridge::longestStop() {
    constexpr double kLongestStop = 5.0;
    static const double seconds = [] {
        const char* v = getenv("IOS32_LONGEST_STOP");
        const double asked = v && *v ? atof(v) : 0;
        return asked > 0 ? asked : kLongestStop;
    }();
    return seconds;
}

uint32_t ObjCBridge::stopAsker() const {
    return current_thread_ ? 2 + static_cast<uint32_t>(current_thread_ - threads_.data()) : 1;
}

std::atomic<uint32_t>& ObjCBridge::stopsAskedBy(uint32_t who) {
    if (who >= 2 && who - 2 < threads_.size()) return threads_[who - 2].stops_asked;
    return main_stops_asked_;
}

void ObjCBridge::stopLifted(uint32_t who) {
    if (!who) return;
    std::atomic<uint32_t>& asked = stopsAskedBy(who);
    // Never below zero: the count is put back by the call it was raised in
    // (see callGuest) and by a slot's next occupant, and a resume can come
    // after either.
    uint32_t n = asked.load(std::memory_order_acquire);
    while (n > 0 && !asked.compare_exchange_weak(n, n - 1, std::memory_order_acq_rel)) {
    }
}

bool ObjCBridge::stopBoundIsTheAskers() {
    static const bool on = [] {
        const char* v = getenv("IOS32_STOP_WHILE_ASKED");
        return !(v && v[0] == '0');
    }();
    return on;
}

bool ObjCBridge::stopAskerAtWork(uint32_t who) {
    if (!stopBoundIsTheAskers() || !who) return false;
    // The main context, and a callback's: there for as long as the call the
    // stop was asked in has not returned. A call that ends with stops of its
    // own still standing -- returned, or cut at an abort -- puts the count
    // back, and that is the asker gone. See callGuest.
    if (who == 1) return main_stops_asked_.load(std::memory_order_acquire) > 0;
    if (who - 2 >= threads_.size()) return false;
    // threads_ is reserved whole when the bridge is made, so a slot does not
    // move; and a slot's next occupant starts with no stops asked.
    const GuestThread& a = threads_[who - 2];
    if (a.stops_asked.load(std::memory_order_acquire) == 0) return false;
    // Ended: a thread whose start routine returned, or that died where it
    // stood. An adopted slot is `done` from the start and alive while it is
    // adopted; see adoptGuestContext.
    if (a.done && !a.adopted) return false;
    // Waiting for a lock, a condition or a semaphore, or stopped itself.
    // What it waits for may be in the hands of a context it stopped, and
    // then nothing lifts either; a wait that ends is seen ended at the next
    // look, a fifth of a millisecond on. A sleep is not in the list: it ends
    // by itself.
    return !(a.suspend_parked.load(std::memory_order_acquire) != 0 || a.wait_cond ||
             a.wait_sem || a.wait_mutex);
}

bool ObjCBridge::machThreadSuspend(uint32_t port) {
    // The first few, with whom they name: a stop that names nobody is the
    // first thing to rule out when a collector's read is refused.
    static std::atomic<uint32_t> asked{0};
    if (asked.fetch_add(1, std::memory_order_relaxed) < 8) {
        const MachThreadPort d = describeMachThreadPort(port);
        NSLog(@"ios32: thread_suspend(%#x): %s%s", port,
              !d.names_a_context ? "names no context"
              : d.is_the_main   ? "the main context"
                                : "a context",
              d.names_a_context && d.is_the_caller ? ", the caller" : "");
    }
    // The main context, which is not in threads_ and has no thread of its own.
    // It parks at its next trap; see parkMainContext and dispatch.
    if (port && port == main_identity_) {
        if (!current_thread_) return false;  // itself, and it is running
        main_suspends_.fetch_add(1, std::memory_order_acq_rel);
        // Whose stop it is; see stopAskerAtWork. A stop withdrawn below goes
        // through machThreadResume, which takes this back.
        main_stopped_by_.store(stopAsker(), std::memory_order_release);
        stopsAskedBy(stopAsker()).fetch_add(1, std::memory_order_acq_rel);
        // Long enough to cover a main context that is not running guest code
        // at the moment it is asked to stop.
        //
        // The park points -- a trap, and the end of a guest slice -- are both
        // inside a callback, so a main context sitting in the host's run loop
        // between two frames has nowhere to reach until the next one starts.
        // A quarter of a second was the first answer and it is short enough to
        // fall between frames of an app that is loading rather than drawing:
        // a display link can run at a frame every second or two while a scene
        // loads. A refusal is not a lesser answer here, it is the whole failure
        // -- Boehm skips the thread it could not stop, asks for its registers
        // anyway, and answers the refusal with ABORT("thread_get_state
        // failed"), which kills its collector inside a frame with the
        // allocation lock in hand.
        //
        // Shorter than parkMainContext's own backstop, so that a stop which
        // cannot be granted is withdrawn well before a context that granted
        // one would let itself go.
        constexpr double kMainStopWait = 2.0;
        const double until = CFAbsoluteTimeGetCurrent() + kMainStopWait;
        if (!main_parked_interpreter_.load(std::memory_order_acquire)) {
            HostCall outside(*this);
            while (!main_parked_interpreter_.load(std::memory_order_acquire) &&
                   CFAbsoluteTimeGetCurrent() < until) {
                std::this_thread::sleep_for(std::chrono::microseconds(200));
            }
        }
        if (main_parked_interpreter_.load(std::memory_order_acquire)) {
            countMachStop(true);
            return true;
        }
        // Withdrawn, because a request that could not be granted must not be
        // granted later. Left standing it parks the context at some trap after
        // the caller has given up and gone on -- and whatever that caller then
        // waits for, this context is the one that was going to do it.
        //
        // Said, because a refusal here is what a collector answers with an
        // abort: the run that follows one is a run whose stop-the-world did
        // not stop the world.
        static uint32_t said = 0;
        if (++said <= 8) {
            NSLog(@"ios32: the main context did not reach a trap in %.2f s, so "
                  @"the stop asked for it was withdrawn",
                  kMainStopWait);
        }
        machThreadResume(port);
        countMachStop(false);
        return false;
    }
    GuestThread* t = threadForPort(port);
    if (!t || t == current_thread_) return false;
    // Already as still as a stop could make it: no guest code is running on
    // it. Granted without a park; see machThreadRegisters for what it reads.
    if (!t->interpreter || t->done) {
        countMachStop(true);
        return true;
    }
    t->suspends.fetch_add(1, std::memory_order_acq_rel);
    // Whose stop it is, as for the main context above.
    t->stopped_by.store(stopAsker(), std::memory_order_release);
    stopsAskedBy(stopAsker()).fetch_add(1, std::memory_order_acq_rel);
    // A context that is already sitting on a condition variable, a semaphore,
    // a guest mutex or a sleep is as still as one that parked, and it will not
    // reach the park while it is there.
    //
    // The mutex is in that list because a thread waiting for one has stopped
    // at a trap exactly as the other three have -- and leaving it out is not a
    // stop granted late, it is a collector's abort. Measured: a Mono thread
    // waits on a guest mutex the whole time a scene loads, Boehm asked to stop
    // it, was refused, asked for its registers anyway and answered the refusal
    // with ABORT("thread_get_state failed") -- inside the player loop, which
    // leaves Unity's re-entry flag set. Every frame after that printed
    // "PlayerLoop called recursively!" and drew nothing.
    auto still = [t] {
        return t->suspend_parked.load(std::memory_order_acquire) != 0 ||
               t->in_host_call.load(std::memory_order_acquire) != 0 ||
               t->wait_cond || t->wait_sem || t->wait_mutex ||
               t->sleep_until > 0;
    };
    // Withdrawn if it cannot be granted; see the main context's arm above.
    const uint64_t steps_at_the_ask = t->stepsSoFar();
    const bool granted = [&] {
        // Waited for outside the bridge's own section. The context being asked
        // to park may be inside it at this moment, and a wait that held the
        // lock it needs to get out would be this thread waiting for that one
        // and that one waiting for this.
        const double until = CFAbsoluteTimeGetCurrent() + 0.25;
        if (!still()) {
            HostCall outside(*this);
            while (!still() && CFAbsoluteTimeGetCurrent() < until) {
                std::this_thread::sleep_for(std::chrono::microseconds(200));
            }
        }
        return still();
    }();
    if (!granted) {
        // What the context was doing instead of parking, because a withdrawn
        // stop is the whole of the failure that follows it and no other line
        // says why this one could not be granted. The step count is the
        // question: a context that ran instructions through the wait is
        // executing guest code and simply did not reach a slice boundary,
        // while one that ran none is stopped somewhere this side put it -- in
        // a host call, or waiting for something that is not on the four-way
        // list `still` tests.
        static uint32_t said = 0;
        if (++said <= 8) {
            NSLog(@"ios32: the stop asked for port %#x was withdrawn: %llu "
                  @"step(s) run while it was waited for, pc %#x, %u guest "
                  @"lock(s) held, cond %#x sem %#x mutex %#x sleep %d",
                  port, (unsigned long long)(t->stepsSoFar() - steps_at_the_ask),
                  t->interpreter ? t->interpreter->cpu().r[15] : 0,
                  t->locks_held.load(std::memory_order_acquire), t->wait_cond,
                  t->wait_sem, t->wait_mutex, t->sleep_until > 0);
        }
        machThreadResume(port);
    }
    countMachStop(granted);
    return granted;
}

uint32_t ObjCBridge::pauseHostCallMark() {
    if (!current_thread_) return 0;
    return current_thread_->in_host_call.exchange(0, std::memory_order_acq_rel);
}

void ObjCBridge::resumeHostCallMark(uint32_t was) {
    if (was && current_thread_) {
        current_thread_->in_host_call.store(was, std::memory_order_release);
    }
}

void ObjCBridge::machThreadResume(uint32_t port) {
    // And the asker has one fewer outstanding, whoever makes the resume: a
    // stop is lifted by the thread that asked for it in every collector, and
    // a guest that lifts one from somewhere else has still lifted that one.
    if (port && port == main_identity_) {
        if (main_suspends_.load(std::memory_order_acquire) > 0) {
            main_suspends_.fetch_sub(1, std::memory_order_acq_rel);
            stopLifted(main_stopped_by_.load(std::memory_order_acquire));
        }
        return;
    }
    GuestThread* t = threadForPort(port);
    if (!t) return;
    if (t->suspends.load(std::memory_order_acquire) > 0) {
        t->suspends.fetch_sub(1, std::memory_order_acq_rel);
        stopLifted(t->stopped_by.load(std::memory_order_acquire));
    }
}

const CpuState* ObjCBridge::machThreadRegisters(uint32_t port) {
    const MachThreadPort d = describeMachThreadPort(port);
    if (!d.names_a_context || d.is_the_caller || d.running) return nullptr;
    if (port == main_identity_) {
        Interpreter* p = main_parked_interpreter_.load(std::memory_order_acquire);
        return p ? &p->cpu() : nullptr;
    }
    GuestThread* t = threadForPort(port);
    if (!t) return nullptr;
    // A context that is not running guest code at all: a callback's, whose
    // host thread has gone back to its framework, or a thread that has ended.
    // It holds nothing on any guest stack, so its registers are an empty
    // stack -- the sp at the top pthread_get_stackaddr_np answered for it,
    // which leaves a collector's scan from sp to that top with nothing in it.
    // TiCore's MachineStackMarker registers every thread that ever entered
    // its context and reads each one at every collection: a JavaScript thread
    // that asked about a framework thread a timer had once run JavaScript on
    // was refused, and CRASH()ed.
    //
    // The top of *its* stack, though, for a thread that had one. A thread the
    // guest made with pthread_create ran on a stack of its own (in the guest's
    // heap then, in the region under the slices now), and a
    // collector recorded that stack's top when the thread registered; the
    // main stack's top is a different run of memory altogether. A guest's
    // Boehm asked about a pool thread that had just exited, was told sp
    // 0x34100000, and scanned from there up to the thread's own top at
    // 0x52345ffc -- across everything between, and into the first page nothing
    // was mapped at. From its own top the scan is empty, which is what a thread
    // holding nothing on its stack has.
    if (!t->interpreter || t->done) {
        static CpuState idle = [] {
            CpuState c{};
            c.sp() = kGuestStackTop;
            return c;
        }();
        if (!t->stack_base) return &idle;
        thread_local CpuState own;
        own = CpuState{};
        own.sp() = t->stack_base + kGuestThreadStackSize;
        return &own;
    }
    return &t->interpreter->cpu();
}

ObjCBridge::MachThreadPort ObjCBridge::describeMachThreadPort(uint32_t port) {
    MachThreadPort out;
    for (GuestThread& t : threads_) {
        if (!t.port || t.done) continue;
        ++out.contexts;
    }
    ++out.contexts;  // the main context, which is not in threads_
    if (port == main_identity_) {
        out.names_a_context = true;
        out.is_the_main = true;
        out.is_the_caller = current_thread_ == nullptr;
        out.suspends = main_suspends_.load(std::memory_order_acquire);
        // Parked when it has reached the trap it parks at; see dispatch.
        out.running =
            main_parked_interpreter_.load(std::memory_order_acquire) == nullptr;
        return out;
    }
    if (GuestThread* t = threadForPort(port)) {
        out.names_a_context = true;
        out.is_the_caller = t == current_thread_;
        out.suspends = t->suspends.load(std::memory_order_acquire);
        // Parked is what this side can say honestly: a context sitting on a
        // condition variable, a semaphore, a guest mutex or a sleep is not
        // executing, and its registers are the ones it stopped with.
        //
        // The same list as machThreadSuspend's `still`, and it has to be the
        // same list: one decides whether a stop can be granted and the other
        // whether the registers may be read, and a context that is still
        // enough for the first is still enough for the second. The mutex was
        // missing from both, and so was the host call. What it cost: a Mono
        // thread waits on a guest mutex for the whole of a scene load, so this
        // called it running, machThreadRegisters answered nullptr, and Boehm
        // answered that with ABORT("thread_get_state failed") inside the player
        // loop. Unity's re-entry flag was left set and every frame afterwards
        // printed "PlayerLoop called recursively!" and drew nothing.
        out.running = !(t->suspend_parked.load(std::memory_order_acquire) ||
                        t->in_host_call.load(std::memory_order_acquire) ||
                        t->wait_cond || t->wait_sem || t->wait_mutex ||
                        t->sleep_until > 0 || t->done || !t->started);
    }
    return out;
}

void ObjCBridge::clearIdentity(uint32_t identity) {
    memset(memory_.host(identity), 0, kThreadIdentitySize);
    memory_.write<uint32_t>(identity + kThreadTsdOffset, identity);
}

void ObjCBridge::clearTsdSlot(uint32_t key) {
    if (!key || key >= kThreadTsdSlots) return;
    auto clear = [&](uint32_t identity) {
        if (identity) memory_.write<uint32_t>(identity + kThreadTsdOffset + key * 4, 0);
    };
    clear(main_identity_);
    for (const GuestThread& t : threads_) clear(t.identity);
}

uint32_t ObjCBridge::contextId() const {
    // Two loads and a branch, and deliberately nothing else: this is what
    // _pthread_self answers with, and _pthread_self is 37.9% of the traps in
    // the benchmark mix -- more than every string function put together. It is
    // answered outside the bridge's critical section, so it may not allocate,
    // may not touch a container and may not read anything another host thread
    // writes. current_thread_ is this thread's own, and main_identity_ is
    // allocated once in the constructor.
    if (GuestThread* t = current_thread_) return t->identity;
    return main_identity_;
}

void ObjCBridge::idlePump() {
    // The same turn every callback takes; see takeGuestTurn(). This pump was
    // the one way into guest code that did not take it, and before-waiting is
    // precisely when a framework's own thread is likeliest to be inside a
    // callback: an NSOperationQueue ran a guest operation's
    // start/isExecuting/isFinished on a queue thread of its own while the main
    // thread was pumping here, and the crash report put the fault in
    // pumpThreads. Nothing was ever declined because nothing was ever held --
    // 24 off-thread callbacks, 0 declined, and two guest runs at once.
    //
    // try_lock and never a wait: an idle pump is opportunistic work, and
    // blocking the main thread behind a framework's thread is the very thing
    // the timed acquire in trampolineEntry exists to avoid. A missed pump
    // costs one wake.
    //
    // And not while another context is queued for it either. A pthread mutex
    // hands nothing over in order, so a try_lock from the thread that released
    // it a moment ago takes it back ahead of a thread that has been blocked on
    // it since -- and this one re-arms 1.5 ms after every 6 ms bite, which is
    // most of the wall clock. The waiter is a callback the guest is owed; a
    // bite is spare time. See regainGuestTurn for what being starved here
    // costs a thread whose whole body is a run loop.
    // A finished audio buffer is the one errand here that cannot wait for a
    // quiet moment.
    //
    // Everything else this function does is spare work, taken if the turn
    // happens to be free. Handing a
    // played buffer back to the guest is not: the guest refills it from that
    // callback and enqueues it again, so a delivery that never happens is a
    // track that stops. A guest that holds the turn almost continuously from
    // its game thread, which parks in a loop and only lets go across its own
    // sleep, made an opportunistic try_lock lose the race nearly every time,
    // and its music played the buffers it had primed and went silent.
    //
    // So when a buffer is waiting this asks for the turn instead of trying for
    // it, with a bound short enough that the main thread is never held up in
    // any way a person could see. It is still one pump: what it wins is one
    // callback, not the loop.
    // Before anything is asked for, because the answer decides nothing else
    // and a pass that is going to turn back should not spend the wait below
    // getting there. This thread's own count: `depth_` is the session's, and
    // an app whose game loop lives inside a callGuest keeps it above zero from
    // the moment that loop starts -- which closed this function permanently
    // for the very kind of app the audio pump was written for. See calls_here_.
    if (calls_here_ != 0) return;
    const bool audio_waiting = audio_.queuesWantService();
    // Work of the main context's own that is due: a block the guest put on its
    // main queue, or host work handed to it. Asked only where the answer
    // changes something, because it takes the section to ask.
    //
    // A thread that wants the turn used to put it off, and for ever: a guest
    // thread waiting on a semaphore with a timeout gives the turn up and asks
    // for it back on every pass, so there is always somebody who wants it,
    // and this pump stepped aside every time -- while the block that would
    // have posted the semaphore sat in queued_blocks_. See the no-thread
    // return below for the other half.
    auto mainWorkDue = [this] {
        BridgeSection peek(*this);
        if (!host_work_.empty()) return true;
        if (queued_blocks_.empty()) return false;
        const double now = dispatchNow() / 1e9;
        // A block waiting for a thread is the main thread's work only as far
        // as putting it out goes, and that is work only while a thread is to
        // be had: with every one out, taking the turn for it would hold up the
        // very threads it is waiting on.
        const bool free_thread = aGuestThreadToBeHad();
        for (const QueuedBlock& b : queued_blocks_) {
            // A dispatch_after whose time has come is owed its queue, which
            // the pump gives it (startTimedBlocks), whatever happens then.
            if (b.timed && now >= b.due) return true;
            if (b.wants_thread && !free_thread) continue;
            if (blockDue(b, now)) return true;
        }
        return false;
    };
    const bool wanted = guest_turn_wanted_.load(std::memory_order_relaxed) != 0;
    const bool main_due = wanted && mainWorkDue();
    if (!audio_waiting && !main_due && wanted) {
        ++idle_pumps_skipped_;
        armWakeAt(CFAbsoluteTimeGetCurrent() + 0.0015);
        return;
    }
    GuestTurn turn(*this, audio_waiting || main_due ? 0.004 : 0.0);
    if (!turn.held()) {
        ++idle_pumps_skipped_;
        armWakeAt(CFAbsoluteTimeGetCurrent() + 0.0015);
        return;
    }
    // And the bridge, for the same reason releaseGuestCode takes it: every
    // test below reads shared state that the turn used to cover by being the
    // mutex.
    BridgeSection section(*this);
    // Only from a settled main thread: never re-entrantly (pumping_), and --
    // tested above, before the turn is asked for -- never inside a guest
    // callback of this thread's own. A stopped session declines outright: its
    // observer is gone, but one last before-waiting callback can already be on
    // its way here.
    if (shut_down_ || pumping_ || pumping_audio_) return;
    bool any = false;
    for (const GuestThread& t : threads_) any |= !t.done;
    // With no live thread the pump is made only for the main queue's own work,
    // and the audio below is made either way: they used to share one return,
    // and that cost a guest its music.
    //
    // The test here was once for a cooperative thread record, and with every
    // guest thread on a host thread of its own there was none for the whole
    // of every session: this function turned back at that line every time,
    // and the audio pump after it never ran once. An AudioQueue's finished buffers are handed to the guest from
    // there, so the guest was never told a buffer was free, never refilled
    // one, and every track played exactly the buffers it had primed and then
    // stopped.
    //
    // And the same return took the main queue with it. A block the guest
    // dispatches to its main queue from a thread of its own is run by
    // pumpThreads and by nothing else, so it waited for whatever next called
    // into the guest on the main thread -- a touch, a timer -- and on a screen
    // with neither it did not run at all. A UI-thread watchdog that pings the
    // main queue, waits two seconds on a semaphore for the answer, and crashes
    // the app on purpose after two misses did exactly that, on a screen nobody
    // was touching.
    // The main queue's blocks have places of their own on the host's
    // (askMainQueue), and this runs what is left when none is to come: one
    // that was turned away there, or that a source gave the queue since.
    const bool main_too = main_queue_asks_.load(std::memory_order_relaxed) <= 0;
    if (!any) {
        armIdleWake();
        if (!queued_blocks_.empty() || !host_work_.empty()) pumpThreads(false, main_too);
        pumpAudioOnce();
        return;
    }
    // One pump, unpaced: the interval is for the pump sites inside a frame,
    // and this is the run loop's spare time. It used to be a chain of bites
    // of the cooperative scheduler's, re-armed for as long as a thread was
    // runnable; a thread with a host thread of its own needs none of that,
    // and what is left is the guest work that is not a thread.
    pumpThreads(false, main_too);
    armIdleWake();
    // What the threads produced should reach the speaker without waiting for
    // the next guest callback.
    pumpAudioOnce();
}
