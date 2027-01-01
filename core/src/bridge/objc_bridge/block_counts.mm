// Part of core/src/bridge/objc_bridge.mm: the count of the guest's heap blocks and __block variables, and the releases that give them back.
//
// The guest's blocks are the guest's memory, and so is the runtime that
// counts them: libclosure keeps a heap block's references in its own flags
// word -- BLOCK_REFCOUNT_MASK, two to a reference, with BLOCK_DEALLOCATING
// the bit below it and BLOCK_NEEDS_FREE saying the block is the heap's --
// and a __block variable's the same way in the byref's flags. _Block_copy of
// a heap block adds one, _Block_release takes one off, and the release that
// takes it to nought runs the block's dispose helper, which gives back what
// its copy helper took of each capture, and frees the block.
//
// This side copied the guest's literals from the start (blockCopyForGuest)
// and marked every copy global, which is what the runtime does with a block
// that never dies: _Block_copy hands it back, _Block_release leaves it
// alone. So nothing a copy captured was ever given back. An object a block
// on a queue captured, and let go of by everything else, was never told its
// -dealloc, where on a 32-bit iPhone it is told right after the block has
// run (tools/devprobe, ownership.dispatch_async.*). The copies are counted
// now, as the runtime counts them, and the last release is where it is on a
// device.
//
// The last release runs guest code -- the dispose helper, and whatever
// -dealloc a capture's release reaches -- so it is made where the guest may
// be entered: in a trap, which is where the guest's own releases arrive, or
// at the pump. One that arrives anywhere else -- a framework's thread, a host
// block, a call the guest's door refused -- is kept, in order, for the pump's
// next safe point and made there once.
//
// Never a literal: a stack literal is its frame's and a global one is
// __DATA's, and neither is counted here or anywhere. Never a word that is
// not one of our copies either: what counted_blocks_ does not name is said
// and left alone, and so is a release of one already at nought.
// IOS32_BLOCKS_COUNTED=0 is the side as it was.

namespace {

// The flags and the count itself are methods_blocks.mm's (kBlockNeedsFree and
// the rest, countGuestBlockUp). BLOCK_BYREF_HAS_COPY_DISPOSE, a byref's
// helpers after its size:
constexpr uint32_t kByrefHasCopyDispose = 1u << 25;

// Where entering the guest to run a dispose helper is refused on this thread:
// blockFor's marshalling, which enters the guest only to run a literal's copy
// helper. A last release made there waits for the pump.
thread_local uint32_t t_no_block_dispose = 0;

enum class CountDown { Refused, Kept, Last };

}  // namespace

}  // namespace ios32

// The end of a guest -autorelease of one of our copies: the pool's release,
// made at the pump. Only in the session that made it, which a pool drained
// after the session's end is not.
@interface Ios32GuestBlockRelease : NSObject {
@public
    ios32::ObjCBridge* _bridge;
    uint64_t _session;
    uint32_t _block;
}
@end

@implementation Ios32GuestBlockRelease
- (void)dealloc {
    ios32::ObjCBridge::releaseGuestBlockLaterIn(_bridge, _session, _block);
    [super dealloc];
}
@end

namespace ios32 {

bool ObjCBridge::blockDebug() {
    static const bool on = [] {
        const char* v = getenv("IOS32_BLOCKDEBUG");
        return v && *v && strcmp(v, "0") != 0;
    }();
    return on;
}

bool ObjCBridge::blocksCounted() {
    static const bool on = [] {
        const char* v = getenv("IOS32_BLOCKS_COUNTED");
        return !(v && v[0] == '0');
    }();
    return on;
}

// One fewer, and whether that was the last: the count goes to nought and the
// deallocating bit is set in the same exchange, so that nothing counts it up
// again on its way out.
static CountDown countGuestBlockDown(GuestMemory& memory, uint32_t flags_at) {
    for (;;) {
        const uint32_t old = memory.read<uint32_t>(flags_at);
        const uint32_t rc = old & kBlockRefcountMask;
        if (!(old & kBlockNeedsFree) || (old & kBlockDeallocating) || !rc) return CountDown::Refused;
        if (rc == kBlockRefcountMask) return CountDown::Kept;
        const uint32_t now = rc == kBlockRefcountOne
                                 ? ((old & ~kBlockRefcountMask) | kBlockDeallocating)
                                 : old - kBlockRefcountOne;
        if (memory.compareExchange<uint32_t>(flags_at, old, now))
            return rc == kBlockRefcountOne ? CountDown::Last : CountDown::Kept;
    }
}

uint32_t ObjCBridge::retainGuestBlock(uint32_t addr, bool told_a_block, bool* took) {
    if (took) *took = false;
    if (!addr) return 0;
    if (blocksCounted() && counted_blocks_.count(addr)) {
        if (countGuestBlockUp(memory_, addr + 4)) {
            if (took) *took = true;
            if (blockDebug())
                NSLog(@"ios32: block %#x retained, %u now", addr, guestBlockRefCount(addr));
            return addr;
        }
        // At nought and on its way out: a copy of something already given
        // back is a release that came before its retain, and what the
        // caller is handed is not kept for it.
        ++block_counts_.releases_refused;
        static uint32_t said = 0;
        if (++said <= 20)
            NSLog(@"ios32: a reference to the block copy %#x was asked for as it is being "
                  @"given back; none is taken", addr);
        return addr;
    }
    uint32_t copy = addr;
    if (blockCopyForGuest(addr, &copy, told_a_block) && took)
        *took = blocksCounted() && counted_blocks_.count(copy) != 0;
    return copy;
}

void ObjCBridge::releaseGuestBlock(uint32_t addr, const char* who) {
    // Nothing once the guest has gone: a send it left by exiting still ends,
    // and its guest memory goes with the session.
    if (!blocksCounted() || !addr || shut_down_ || died_) return;
    auto it = counted_blocks_.find(addr);
    if (it == counted_blocks_.end()) {
        // A literal's release is nothing, as it is to the runtime: a stack
        // block is its frame's and a global one never dies. Anything else is
        // a word this side never counted -- a copy given back already, or
        // not a block -- and is said, for that is a release the guest
        // believes it made.
        if (!isGuestBlockLiteral(addr)) {
            ++block_counts_.releases_refused;
            static uint32_t said = 0;
            if (++said <= 20)
                NSLog(@"ios32: %s of %#x, which is not a block copy this side has; "
                      @"nothing is done", who ? who : "a release", addr);
        }
        return;
    }
    switch (countGuestBlockDown(memory_, addr + 4)) {
        case CountDown::Refused: {
            ++block_counts_.releases_refused;
            static uint32_t said = 0;
            if (++said <= 20)
                NSLog(@"ios32: %s of the block copy %#x, which is already at nought; "
                      @"nothing is done", who ? who : "a release", addr);
            return;
        }
        case CountDown::Kept:
            if (blockDebug())
                NSLog(@"ios32: block %#x released (%s), %u left", addr, who ? who : "?",
                      guestBlockRefCount(addr));
            return;
        case CountDown::Last:
            break;
    }
    disposeGuestBlock(addr, t_no_block_dispose == 0);
}

void ObjCBridge::releaseGuestBlockLaterIn(ObjCBridge* maker, uint64_t session, uint32_t addr) {
    ObjCBridge* b = live();
    if (b && b == maker && b->serial() == session) b->releaseGuestBlockLater(addr);
}

void ObjCBridge::releaseGuestBlockLater(uint32_t addr) {
    if (!blocksCounted() || !addr || shut_down_ || died_) return;
    std::lock_guard<std::mutex> held(deferred_block_mutex_);
    deferred_block_releases_.push_back({addr, false, false});
    deferred_block_waiting_.store(true, std::memory_order_release);
}

// Where entering the guest was refused at the door -- no call slice left,
// no session running a guest -- the helper has not run and can be run later.
// Any other failure is the helper's own, which ran.
static bool refusedAtTheDoor(const std::string& why) {
    return why == "guest re-entry too deep" || why == "no interpreter context";
}

bool ObjCBridge::disposeGuestBlock(uint32_t copy, bool may_enter) {
    auto it = counted_blocks_.find(copy);
    if (it == counted_blocks_.end()) return true;
    const CountedBlock kept = it->second;
    const uint32_t flags = memory_.read<uint32_t>(copy + 4);
    const uint32_t descriptor = memory_.read<uint32_t>(copy + 16);
    uint32_t helper = 0;
    if ((flags & kBlockHasCopyDispose) && descriptor &&
        memory_.regionEnd(descriptor) >= static_cast<uint64_t>(descriptor) + 16)
        helper = memory_.read<uint32_t>(descriptor + 12);
    if (helper) {
        if (!may_enter || shut_down_ || died_) {
            deferLastRelease(copy, false);
            return false;
        }
        std::string why;
        ++block_counts_.disposals_run;
        if (!callGuestPointer(helper, {copy}, {}, nullptr, &why)) {
            if (refusedAtTheDoor(why)) {
                --block_counts_.disposals_run;
                deferLastRelease(copy, false);
                return false;
            }
            // The session went, or the guest stopped, while it ran: its memory
            // goes with it and nothing more is owed.
            if (shut_down_ || died_) return true;
            NSLog(@"ios32: the dispose helper %#x of the block copy %#x FAILED: %s; "
                  @"the copy is given back all the same", helper, copy, why.c_str());
        }
    }
    // Looked up again: the helper's releases may have given back other copies,
    // and the map with them.
    counted_blocks_.erase(copy);
    auto cached = block_copies_.find(kept.literal);
    if (cached != block_copies_.end() && cached->second.copy == copy) block_copies_.erase(cached);
    recycleInstance(memory_.host(copy), kept.size);
    ++block_counts_.copies_freed;
    if (blockDebug())
        NSLog(@"ios32: block %#x given back%s; %s", copy, helper ? " after its dispose helper" : "",
              guestBlockCountsLine().c_str());
    return true;
}

void ObjCBridge::deferLastRelease(uint32_t addr, bool byref) {
    ++block_counts_.disposals_deferred;
    if (blockDebug())
        NSLog(@"ios32: the last release of the %s %#x waits for the pump",
              byref ? "__block variable" : "block copy", addr);
    std::lock_guard<std::mutex> held(deferred_block_mutex_);
    deferred_block_releases_.push_back({addr, byref, true});
    deferred_block_waiting_.store(true, std::memory_order_release);
}

void ObjCBridge::autoreleaseGuestBlock(uint32_t addr) {
    if (!blocksCounted() || !counted_blocks_.count(addr)) return;
    Ios32GuestBlockRelease* end = [[Ios32GuestBlockRelease alloc] init];
    end->_bridge = this;
    end->_session = serial_;
    end->_block = addr;
    [end autorelease];
}

void ObjCBridge::noteMovedGuestByref(uint32_t moved, uint32_t size) {
    if (!blocksCounted() || !moved) return;
    // Two: the copy whose helper moved it, and the frame that declared it.
    const uint32_t flags = memory_.read<uint32_t>(moved + 8);
    memory_.write<uint32_t>(moved + 8, (flags & ~(kBlockRefcountMask | kBlockDeallocating)) |
                                           kBlockNeedsFree | 2 * kBlockRefcountOne);
    counted_byrefs_[moved] = size;
    ++block_counts_.byrefs_moved;
    if (blockDebug()) NSLog(@"ios32: __block variable moved to %#x (%u bytes), 2 now", moved, size);
}

bool ObjCBridge::retainGuestByref(uint32_t byref) {
    if (!blocksCounted() || !counted_byrefs_.count(byref)) return false;
    if (!countGuestBlockUp(memory_, byref + 8)) return false;
    if (blockDebug())
        NSLog(@"ios32: __block variable %#x retained, %u now", byref, guestBlockRefCount(byref));
    return true;
}

void ObjCBridge::releaseGuestByref(uint32_t byref, const char* who) {
    if (!blocksCounted() || !byref || shut_down_ || died_) return;
    // By its forwarding pointer, as the runtime goes: the frame gives back its
    // own reference by the struct in the frame, which forwards to the heap's.
    uint32_t heap = byref;
    if (!counted_byrefs_.count(heap) && memory_.regionEnd(byref) >= static_cast<uint64_t>(byref) + 8)
        heap = memory_.read<uint32_t>(byref + 4);
    if (!counted_byrefs_.count(heap)) return;  // a variable never moved, which is its frame's
    switch (countGuestBlockDown(memory_, heap + 8)) {
        case CountDown::Refused: {
            ++block_counts_.releases_refused;
            static uint32_t said = 0;
            if (++said <= 20)
                NSLog(@"ios32: %s of the __block variable %#x, which is already at nought; "
                      @"nothing is done", who ? who : "a release", heap);
            return;
        }
        case CountDown::Kept:
            if (blockDebug())
                NSLog(@"ios32: __block variable %#x released (%s), %u left", heap,
                      who ? who : "?", guestBlockRefCount(heap));
            return;
        case CountDown::Last:
            break;
    }
    destroyGuestByref(heap, t_no_block_dispose == 0);
}

bool ObjCBridge::destroyGuestByref(uint32_t heap, bool may_enter) {
    auto it = counted_byrefs_.find(heap);
    if (it == counted_byrefs_.end()) return true;
    const uint32_t size = it->second;
    const uint32_t flags = memory_.read<uint32_t>(heap + 8);
    const uint32_t helper =
        (flags & kByrefHasCopyDispose) && size >= 24 ? memory_.read<uint32_t>(heap + 20) : 0;
    if (helper) {
        if (!may_enter || shut_down_ || died_) {
            deferLastRelease(heap, true);
            return false;
        }
        std::string why;
        ++block_counts_.disposals_run;
        if (!callGuestPointer(helper, {heap}, {}, nullptr, &why)) {
            if (refusedAtTheDoor(why)) {
                --block_counts_.disposals_run;
                deferLastRelease(heap, true);
                return false;
            }
            if (shut_down_ || died_) return true;
            NSLog(@"ios32: the byref_destroy helper %#x of the __block variable %#x FAILED: "
                  @"%s; the variable is given back all the same", helper, heap, why.c_str());
        }
    }
    counted_byrefs_.erase(heap);
    recycleInstance(memory_.host(heap), size);
    ++block_counts_.byrefs_freed;
    if (blockDebug())
        NSLog(@"ios32: __block variable %#x given back%s; %s", heap,
              helper ? " after its byref_destroy helper" : "", guestBlockCountsLine().c_str());
    return true;
}

void ObjCBridge::runDeferredBlockReleases() {
    if (!deferred_block_waiting_.load(std::memory_order_acquire)) return;
    std::vector<DeferredBlockRelease> due;
    {
        std::lock_guard<std::mutex> held(deferred_block_mutex_);
        due.swap(deferred_block_releases_);
        deferred_block_waiting_.store(false, std::memory_order_release);
    }
    if (shut_down_ || died_) return;
    for (const DeferredBlockRelease& d : due) {
        if (d.swift) {
            countSwiftObject(d.addr, false);
        } else if (d.last) {
            if (d.byref) destroyGuestByref(d.addr, true);
            else disposeGuestBlock(d.addr, true);
        } else if (d.byref) {
            releaseGuestByref(d.addr, "a release made later");
        } else {
            releaseGuestBlock(d.addr, "a release made later");
        }
    }
}

uint32_t ObjCBridge::guestBlockRefCount(uint32_t addr) const {
    uint32_t at = 0;
    if (counted_blocks_.count(addr)) at = addr + 4;
    else if (counted_byrefs_.count(addr)) at = addr + 8;
    if (!at) return 0;
    return (memory_.read<uint32_t>(at) & kBlockRefcountMask) / kBlockRefcountOne;
}

std::string ObjCBridge::guestBlockCountsLine() const {
    char line[256];
    snprintf(line, sizeof line,
             "block copies %llu made, %llu given back, %zu alive; __block variables %llu "
             "moved, %llu given back, %zu alive; dispose helpers %llu run, %llu put off; "
             "releases refused %llu",
             (unsigned long long)block_counts_.copies_made,
             (unsigned long long)block_counts_.copies_freed, counted_blocks_.size(),
             (unsigned long long)block_counts_.byrefs_moved,
             (unsigned long long)block_counts_.byrefs_freed, counted_byrefs_.size(),
             (unsigned long long)block_counts_.disposals_run,
             (unsigned long long)block_counts_.disposals_deferred,
             (unsigned long long)block_counts_.releases_refused);
    return line;
}

ObjCBridge::NoGuestEntryForBlocks::NoGuestEntryForBlocks() { ++t_no_block_dispose; }
ObjCBridge::NoGuestEntryForBlocks::~NoGuestEntryForBlocks() { --t_no_block_dispose; }

// The release of an object a copy captured, made by the copy's dispose helper
// through _Block_object_dispose: what _Block_object_assign's retain took, given
// back the way the guest's objc_release gives back its own -- against the
// ledger where the object is a host one, and to its -dealloc where that was
// its last reference. Nothing for a word that is no object now, as
// objc_release does nothing for one.
void ObjCBridge::guestReleasesCapturedObject(uint32_t word) {
    if (!word || countSwiftObject(word, false)) return;
    id o = (id)objectFor(word);
    if (!o || !messageable(o)) return;
    if (!(reinterpret_cast<uintptr_t>(o) >> 63) &&
        !isRegisteredClass((const void*)object_getClass(o))) {
        static uint32_t said = 0;
        if (++said <= 8)
            NSLog(@"ios32: a block's capture %#x (%p) is released, and its class is not one; "
                  @"it is gone, and nothing is counted", word, (void*)o);
        return;
    }
    if (!ledgered(word) || guestMayRelease(o)) {
        guestLetGoOfItsLast(o);
        [o release];
    } else {
        noteDeclinedRelease(o, object_getClassName(o), "_Block_object_dispose", word, true);
    }
}

// ---- the wrappers a send hands a framework
//
// blockFor's wrapper is a global block standing for a heap copy of the
// guest's literal, and keeps that copy for the session: a framework's
// _Block_copy and _Block_release of a global block are nothing, so nothing
// here could tell when the framework let go. A completion handler, an
// operation's block, a notification observer's or an animation's kept what
// it captured for good. The wrapper a send hands a framework where it takes
// a block is a stack block instead, as the literal it stands for is on a
// device: a framework that keeps it copies it, and the runtime runs the
// wrapper's copy helper over the copy, which takes a reference to the guest's
// heap copy -- and its dispose helper when the framework's last reference
// goes, which gives it back, at the pump. The send's own reference is the
// literal's: it goes at the end of the send (WrapperScope), so a block the
// framework only called is given back as soon as the call has returned.
//
// One wrapper for each literal and shape, its guest bytes the send's that
// handed it over last: what a framework keeps is its copy, and the copy keeps
// the guest bytes it was made with. The wrapper counts the sends under way
// that handed it over (`in_flight`); once there are none it is a stack block
// whose frame has gone, its guest copy given back with the send, and a copy
// made of it then takes nothing and a call through it is declined
// (scopedWrapperCallable, which trampolineCall asks).

namespace {

// The innermost send under way on this thread, which takes the references
// for the wrappers it hands over.
thread_local ObjCBridge::WrapperScope* t_wrapper_scope = nullptr;

// The framework's copy of a wrapper: a reference to the guest's heap copy,
// where that copy is a live one of ours. Any thread, without the bridge: the
// count is the copy's flags, and the send that handed the wrapper over still
// holds its own reference while the framework copies it -- which is why a
// copy made once no send that handed the wrapper over is under way takes
// nothing: the guest's copy may have been given back, and the cell it was in
// handed to another object, whose word at +4 is no count.
void scopedWrapperCopied(void* dst, const void* src) {
    auto* copy = static_cast<GuestBlock*>(dst);
    const auto* wrapper = static_cast<const GuestBlock*>(src);
    copy->holds = false;
    ObjCBridge* b = copy->bridge;
    if (!b || ObjCBridge::live() != b || b->serial() != copy->session || !copy->guest) return;
    if (!__atomic_load_n(&wrapper->in_flight, __ATOMIC_ACQUIRE)) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 20)
            NSLog(@"ios32: a framework copied the wrapper of the guest's block %#x after the "
                  @"send that handed it over had ended; the copy holds nothing of it",
                  copy->guest);
        return;
    }
    copy->holds = countGuestBlockUp(b->memory(), copy->guest + 4);
    if (!copy->holds) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 20)
            NSLog(@"ios32: a framework copied the wrapper of the guest's block %#x, which is "
                  @"no live copy of ours; the copy holds nothing of it", copy->guest);
    }
}

void scopedWrapperDisposed(const void* block) {
    const auto* copy = static_cast<const GuestBlock*>(block);
    if (copy->holds) ObjCBridge::releaseGuestBlockLaterIn(copy->bridge, copy->session, copy->guest);
}

// Whether a call through a block may enter the guest. Any block but one of
// these wrappers, yes; the wrapper itself -- no BLOCK_NEEDS_FREE, the
// runtime's mark of a heap copy -- only while a send that handed it over is
// under way, as a stack literal is only its frame's; a framework's copy of it
// only where the copy took a reference.
bool scopedWrapperCallable(const void* block) {
    const auto* b = static_cast<const GuestBlock*>(block);
    if (!b || static_cast<const void*>(b->descriptor) !=
                  static_cast<const void*>(&kScopedGuestBlockDescriptor))
        return true;
    if (!(static_cast<uint32_t>(b->flags) & kBlockNeedsFree))
        return __atomic_load_n(&b->in_flight, __ATOMIC_ACQUIRE) > 0;
    return b->holds;
}

}  // namespace

bool ObjCBridge::blockWrappersCounted() {
    static const bool on = [] {
        const char* v = getenv("IOS32_BLOCK_WRAPPERS_COUNTED");
        return !(v && v[0] == '0');
    }();
    return on;
}

ObjCBridge::WrapperScope::WrapperScope(ObjCBridge& b) : bridge(b), outer(t_wrapper_scope) {
    t_wrapper_scope = this;
}

ObjCBridge::WrapperScope::~WrapperScope() {
    t_wrapper_scope = outer;
    // Out of flight first, so that no copy made from here takes a reference
    // to a guest copy the releases below give back.
    for (void* w : wrappers)
        __atomic_fetch_sub(&static_cast<GuestBlock*>(w)->in_flight, 1, __ATOMIC_ACQ_REL);
    for (uint32_t copy : held) bridge.releaseGuestBlock(copy, "the end of the send it was handed to");
}

void* ObjCBridge::scopedBlockFor(uint32_t addr, const char* selector) {
    if (!t_wrapper_scope || !addr || !blocksCounted() || !blockWrappersCounted() ||
        native_blocks_.count(addr))
        return blockFor(addr, selector);
    const uint32_t end = memory_.regionEnd(addr);
    if (end <= addr || end - addr < kGuestBlockHeader) return blockFor(addr, selector);
    // A literal in a frame, or a copy of ours; anything else -- a global
    // literal, a block of a runtime the guest carries -- as before.
    if (!stackBlockSize(addr) && !isCountedGuestBlock(addr)) return blockFor(addr, selector);
    NoGuestEntryForBlocks marshalling;  // as blockFor
    const uint32_t flags = memory_.read<uint32_t>(addr + 4);
    const uint32_t invoke = memory_.read<uint32_t>(addr + 12);
    const uint32_t descriptor = memory_.read<uint32_t>(addr + 16);
    if (!invoke) return nullptr;
    // The shape blockFor reads, in its order: the caller's, then the block's
    // own. One that says none is blockFor's to refuse, and to say so.
    std::string signature;
    if (const char* known = blockSignatureFor(selector)) signature = known;
    else if (const char* known = blockSignatureFor(exchangedName(selector))) signature = known;
    if (signature.empty() && (flags & kBlockHasSignature) && descriptor) {
        const uint32_t at = descriptor + ((flags & kBlockHasCopyDispose) ? 16 : 8);
        const uint32_t desc_end = memory_.regionEnd(descriptor);
        if (desc_end > at && desc_end - at >= 4) signature = guestString(memory_.read<uint32_t>(at));
    }
    if (signature.empty()) return blockFor(addr, selector);
    signature = widenFrameworkStructs(std::move(signature));

    GuestBlock* wrapper = nullptr;
    const auto key = std::make_tuple(addr, invoke, descriptor, signature);
    auto have = scoped_wrappers_.find(key);
    if (have != scoped_wrappers_.end()) {
        wrapper = static_cast<GuestBlock*>(have->second);
    } else {
        char named[32];
        snprintf(named, sizeof named, "block %#x", invoke);
        auto* t = new Trampoline();
        t->bridge = this;
        t->guest_imp = invoke;
        t->selector = named;
        t->encoding = signature;
        t->block = addr;
        if (!prepareTrampoline(t, 1) || !t->shape->args[0].is_block) {
            ++trampolines_failed_;
            NSLog(@"ios32: no trampoline for the block at %#x (%s)", addr, signature.c_str());
            if (t->closure) ffi_closure_free(t->closure);
            delete t;
            return nullptr;
        }
        ++trampolines_;
        static void* const stack_class = dlsym(RTLD_DEFAULT, "_NSConcreteStackBlock");
        wrapper = new GuestBlock();
        wrapper->isa = stack_class;
        wrapper->flags = static_cast<int32_t>(kBlockHasCopyDispose);
        wrapper->reserved = 0;
        wrapper->invoke = t->code;
        wrapper->descriptor = reinterpret_cast<const NativeBlockDescriptor*>(&kScopedGuestBlockDescriptor);
        wrapper->guest_invoke = invoke;
        wrapper->guest_descriptor = descriptor;
        wrapper->hold_only = false;
        wrapper->bridge = this;
        wrapper->session = serial_;
        wrapper->holds = false;
        wrapper->in_flight = 0;
        scoped_wrappers_[key] = wrapper;
        if (scoped_wrappers_.size() <= 20)
            NSLog(@"ios32: block %#x invoke %#x (%s), handed over for %s", addr, invoke,
                  signature.c_str(), selector ? selector : "a call");
    }
    // This send's reference: the literal copied -- once, whoever asks; see
    // blockCopyForGuest -- or a copy of ours counted, and given back at the
    // end of the send.
    bool took = false;
    const uint32_t body = retainGuestBlock(addr, false, &took);
    if (took) t_wrapper_scope->held.push_back(body);
    wrapper->guest = body;
    wrapper->copy_size = 0;
    __atomic_fetch_add(&wrapper->in_flight, 1, __ATOMIC_ACQ_REL);
    t_wrapper_scope->wrappers.push_back(wrapper);
    return wrapper;
}
