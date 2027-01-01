// Part of core/src/bridge/objc_bridge.mm: who owns what: the guest's references and pools, containers of plain pointers, Swift proxies, and what cannot be an object.
// The host's stand-in for a guest Swift object, made once and kept.
//
// The object itself stays in the guest window with the guest's class_t in its
// first word, which is what Swift's compiled dispatch reads. The stand-in is
// an ordinary instance of the class this side synthesised, so the host's
// runtime can message it, ask its class, retain it -- and every message that
// reaches a guest method goes back through the trampoline with the guest
// object's address as self, because handleFor answers the stand-in with it.
// The contents of a guest _NSContiguousString, read as memory.
//
// Read rather than asked: this runs on whatever thread needed the object, and
// a guest call needs the guest's turn, which is exactly what a thread inside
// a framework's lock must never wait for. The layout is Swift 2's and is the
// version this whole effort is pinned to: isa, two refcount words, then the
// _StringCore -- base pointer, count with two flag bits above it, owner. The
// top bit is the element shift (two-byte characters when set), the bit below
// it says a Cocoa buffer backs the string, in which case the owner *is* the
// original Cocoa object and the right answer is whatever it already was.
//
// A fresh copy every crossing, never cached: the guest heap recycles
// addresses, and a cache keyed by one would answer for whatever lives there
// next.
void* ObjCBridge::hostCopyOfSwiftString(uint32_t obj) const {
    if (memory_.regionEnd(obj) < static_cast<uint64_t>(obj) + 24) return nullptr;
    const uint32_t base = memory_.read<uint32_t>(obj + 12);
    const uint32_t cf = memory_.read<uint32_t>(obj + 16);
    const uint32_t count = cf & 0x3FFFFFFFu;
    const bool wide = (cf >> 31) != 0;
    if (!base) {
        if ((cf >> 30) & 1u) {
            const uint32_t owner = memory_.read<uint32_t>(obj + 20);
            id backing = (id)objectFor(owner);
            if (backing && nativeClassOf(backing) &&
                [backing isKindOfClass:[NSString class]]) {
                return (void*)backing;
            }
            return nullptr;
        }
        return count == 0 ? (void*)@"" : nullptr;
    }
    const uint32_t bytes = count << (wide ? 1 : 0);
    if (count > (1u << 24) || !memory_.isMapped(base) ||
        memory_.regionEnd(base) < static_cast<uint64_t>(base) + bytes) {
        return nullptr;
    }
    const void* src = memory_.host(base);
    NSString* s =
        wide ? [[[NSString alloc]
                   initWithCharacters:static_cast<const unichar*>(src)
                               length:count] autorelease]
             : [[[NSString alloc] initWithBytes:src
                                         length:count
                                       encoding:NSASCIIStringEncoding]
                   autorelease];
    return (void*)s;
}

// A guest-callable stand-in for a block this side owns.
//
// The reverse of blockFor, and the half that was missing: a framework hands
// the guest a completion handler, the guest is compiled to read `invoke` out
// of it and branch there, and handed a null it reads `invoke` out of address
// zero: a URLSession challenge's completion handler ends the session that way.
//
// The literal is the guest's own shape (isa, flags, reserved, invoke,
// descriptor), with `invoke` pointing at a trap of this bridge's making. When
// the guest branches there, dispatch recognises the trap, finds the host block
// this literal stands for, and calls it with the guest's arguments marshalled
// the way a send's are. The flags say global so the guest's own Block_copy
// leaves it alone -- copying it would produce a literal whose invoke is the
// same trap, which is harmless but pointless.
//
// One literal per host block, kept: the guest may hold it past the call, and
// the trap has to keep meaning the same thing. The block is retained for the
// same reason the handle table retains.
//
// Except a block passed to a method of the guest's, which is the caller's and
// stays the caller's unless the guest keeps it. Every such block used to be
// copied here as it arrived and the copy held for good, whatever the guest
// did with it. A caller that checks afterwards that its block is gone finds
// that it is not: Swift hands a closure it passes as non-escaping to
// Objective-C as a block on the heap, lets go of the block when the call
// returns, and ends the process if the closure is still referenced -- "closure
// argument passed as @noescape to Objective-C has escaped". A guest category
// that took over +[UIView animateWithDuration:animations:] and only ever
// called the block had the launcher end that way.
//
// So no reference is taken on arrival. What the literal stands for depends on
// where the block is:
//
//   - in its caller's frame: the block where it is, until the call returns.
//     The literal is listed in the call's scope and forgotten when the scope
//     is left; see endNativeBlockScope.
//   - on the heap: the block for as long as somebody keeps it, through a weak
//     reference. A framework that passes the same block again is handed the
//     same literal, and a guest that calls the literal later calls the block
//     if it is still there -- which is what a guest that stored the pointer
//     without a copy would find on a phone.
//   - global: itself, for good; there is nothing to keep.
//
// Where the guest keeps a literal -- its Block_copy, a retain, a property or
// a strong store, a capture -- the block is copied or retained then, and the
// literal stands for that reference from there on, as every literal used to;
// see keepUnownedNativeBlock. That is a reference the guest asked for, and a
// caller that passed the block as one that would not escape is right to
// object to it. IOS32_BLOCK_SCOPE=0 takes the reference on arrival, as
// before.
static bool nativeBlockScopeOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_BLOCK_SCOPE");
        return !(v && v[0] == '0');
    }();
    return on;
}

// Where a host block is, by what the runtime itself reads to decide what a
// copy of it does -- a block it has copied to the heap is marked as needing
// to be freed, a global one as global, and one that is neither is in a frame
// -- and by its class, read and not messaged, because the pointer is whatever
// a caller passed. A block that is neither the runtime's stack block nor its
// heap block is kept as every block used to be: only those two are known to
// be the caller's to let go of, and only the heap one to take a weak
// reference. Both classes are found without their names (runtime_classes.h):
// the stack one is the storage Block.h declares, the heap one what a copy
// made with Block_copy is.
enum class HostBlockPlace { kFrame, kHeap, kOther };
static HostBlockPlace hostBlockPlace(void* block) {
    struct Head {
        void* isa;
        int32_t flags;
    };
    constexpr int32_t kNeedsFree = 1 << 24, kIsGlobal = 1 << 28;
    const int32_t flags = static_cast<const Head*>(block)->flags;
    if (flags & kIsGlobal) return HostBlockPlace::kOther;
    static const void* const stack_block = (const void*)ios32::stackBlockClass();
    static const void* const heap_block = (const void*)ios32::heapBlockClass();
    const void* cls = nativeClassOf(block);
    if (!cls) return HostBlockPlace::kOther;
    if (flags & kNeedsFree)
        return cls == heap_block ? HostBlockPlace::kHeap : HostBlockPlace::kOther;
    return cls == stack_block ? HostBlockPlace::kFrame : HostBlockPlace::kOther;
}

extern "C" id objc_loadWeakRetained(id* location);

// What is written into a forgotten literal's reserved word, so a call
// through it afterwards can be told from a word this side never made.
constexpr uint32_t kDeadNativeBlock = 0x64656164u;  // "dead"

// The block a literal stands for, if it is there to be called: retained for
// the caller where the literal only borrows it, in which case `retained` says
// so and the caller releases it. Null for a borrowed block that has gone.
void* ObjCBridge::liveNativeBlock(const NativeBlockStandIn& entry, bool* retained) const {
    *retained = false;
    if (!entry.weak) return entry.block;
    id live = objc_loadWeakRetained(static_cast<id*>(entry.weak));
    *retained = live != nil;
    return (void*)live;
}

bool ObjCBridge::standsForNativeBlock(uint32_t literal) const {
    auto it = native_blocks_.find(literal);
    if (it == native_blocks_.end()) return false;
    bool retained = false;
    void* live = liveNativeBlock(it->second, &retained);
    if (retained) [(id)live release];
    return live != nullptr;
}

// A literal stops standing for anything: its entry goes, with the address
// that named it, and its bytes are marked. The bytes themselves are not
// handed out again -- a guest may still hold the address, and a block of its
// own that captured it is recognised by its bytes.
void ObjCBridge::forgetNativeBlock(uint32_t literal) {
    auto it = native_blocks_.find(literal);
    if (it == native_blocks_.end()) return;
    NativeBlockStandIn& entry = it->second;
    auto at = native_block_addrs_.find(entry.block);
    if (at != native_block_addrs_.end() && at->second == literal) native_block_addrs_.erase(at);
    if (entry.weak) {
        objc_storeWeak(static_cast<id*>(entry.weak), nil);
        delete static_cast<id*>(entry.weak);
        --borrowed_native_blocks_;
    }
    if (entry.scoped || entry.weak) --unowned_native_blocks_;
    native_blocks_.erase(it);
    if (memory_.regionEnd(literal) >= static_cast<uint64_t>(literal) + 20)
        memory_.write<uint32_t>(literal + 8, kDeadNativeBlock);
}

uint32_t ObjCBridge::guestBlockForNative(void* block, const std::string& encoding,
                                         NativeBlockScope* scope) {
    if (!block) return 0;
    // Only a block is one. The encoding a trampoline was registered with can
    // say `@?` where the caller passes something else: a button action arrived
    // with the UIButton in the block's place, and Block_copy read a descriptor
    // eight bytes into it and took the launcher down from a tap. Asked of the
    // class without messaging it; anything that is not an NSBlock goes over as
    // the object it is. NSBlock is found as the class the three kinds of block
    // share (runtime_classes.h), not by its name.
    {
        static Class ns_block = ios32::blockBaseClass();
        const void* cls = nativeClassOf(block);
        if (ns_block && cls && !classDescendsFrom(cls, ns_block)) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 5) {
                NSLog(@"ios32: a %s arrived where a block was declared; it is passed "
                      @"as the object it is",
                      class_getName((Class)cls));
            }
            return handleFor(block);
        }
    }
    // Without a scope, copied, always, before anything is remembered about
    // it. A framework hands out stack blocks -- CFNetwork's session delegate
    // does -- and a retain of one of those does nothing at all: the frame is
    // reused, and the next block built there is a different block at the same
    // address. The literal handed to the guest then stood for whatever now
    // lived there, and its recorded signature belonged to the dead one:
    // willCacheResponse's handler was called with the argument list of
    // didReceiveResponse's, so an NSCachedURLResponse went in where an enum
    // belonged and CFNetwork retained a 32-bit guest address.
    //
    // With one, a frame's block is forgotten when the scope is left and a
    // heap block is told from the next block at its address by its weak
    // reference, so neither can be taken for another either.
    const HostBlockPlace place = scope && nativeBlockScopeOn() ? hostBlockPlace(block)
                                                                : HostBlockPlace::kOther;
    const bool scoped = place == HostBlockPlace::kFrame;
    const bool borrowed = place == HostBlockPlace::kHeap;
    if (!scoped && !borrowed) block = Block_copy(block);
    if (!block) return 0;
    auto had = native_block_addrs_.find(block);
    if (had != native_block_addrs_.end()) {
        // The same block again -- Block_copy of a heap block hands the same
        // pointer back -- but only where it still says the same thing about
        // itself. The signature is the whole of that: two blocks that share
        // an address and differ in shape are not one block.
        const uint32_t literal = had->second;
        auto known = native_blocks_.find(literal);
        bool same = known != native_blocks_.end() && known->second.encoding == encoding;
        if (same && known->second.weak) {
            // A borrowed block is the same one only while it is alive: the
            // address of one that has gone is the next block's.
            bool retained = false;
            void* live = liveNativeBlock(known->second, &retained);
            if (retained) [(id)live release];
            same = live == block;
        } else if (same && known->second.scoped != scoped) {
            same = false;
        }
        if (same) {
            // A frame's block met again is one a call further out passed
            // down: that call's scope listed it and that scope forgets it.
            if (!scoped && !borrowed) Block_release(block);
            return literal;
        }
        // An address that names a literal for a block that is no longer
        // there: one that was borrowed and has gone, or a frame's whose
        // scope was never left. It stands for nothing now.
        if (known != native_blocks_.end() && (known->second.weak || known->second.scoped))
            forgetNativeBlock(literal);
    }
    const uint32_t trap = loader_.trapForSymbol("_ios32_native_block");
    if (!trap) return 0;
    // Twenty bytes and the global flag, spelled out because the block
    // constants are declared further down this file with the wrapping code.
    const uint32_t lit = allocGuest(20);
    if (!lit) return 0;
    // The isa the guest's own global blocks carry, which is how the send
    // path knows a block when it sees one -- see isGuestBlockLiteral. It was
    // zero, on the reading that nothing would look: but a guest that keeps a
    // block it is handed sends it -copy, and a timer category called by the
    // host's frameworks had every such -copy refused as "guest bytes rather
    // than an object" and scheduled no timer at all. The stack block's cell
    // where the guest never names the global one; the flag below makes a copy
    // of either the block itself.
    memory_.write<uint32_t>(lit, global_block_isa_ ? global_block_isa_ : stack_block_isa_);
    memory_.write<uint32_t>(lit + 4, 1u << 28);            // BLOCK_IS_GLOBAL
    memory_.write<uint32_t>(lit + 8, 0);                   // reserved
    memory_.write<uint32_t>(lit + 12, trap);               // invoke
    memory_.write<uint32_t>(lit + 16, 0);                  // descriptor
    // The copy above is the reference this holds; nothing releases it. A
    // scoped or a borrowed one holds none.
    NativeBlockStandIn entry{block, encoding, scoped, nullptr};
    if (borrowed) {
        // The borrowed ones that have gone are cleared out before the table
        // has grown to twice what was left the last time.
        if (borrowed_native_blocks_ >= borrowed_sweep_at_) sweepBorrowedNativeBlocks();
        id* slot = new id(nil);
        objc_storeWeak(slot, (id)block);
        entry.weak = slot;
        ++borrowed_native_blocks_;
    }
    native_blocks_[lit] = entry;
    native_block_addrs_[block] = lit;
    if (scoped || borrowed) ++unowned_native_blocks_;
    if (scoped) {
        scope->bridge = this;
        scope->made.push_back(lit);
    }
    return lit;
}

// The literals whose borrowed block has gone, forgotten together. A block a
// framework made for one call leaves an entry behind when it goes, and
// nothing else would ever look at it again.
void ObjCBridge::sweepBorrowedNativeBlocks() {
    std::vector<uint32_t> gone;
    for (const auto& [literal, entry] : native_blocks_) {
        if (!entry.weak) continue;
        bool retained = false;
        void* live = liveNativeBlock(entry, &retained);
        if (retained) [(id)live release];
        if (!live) gone.push_back(literal);
    }
    for (uint32_t literal : gone) forgetNativeBlock(literal);
    borrowed_sweep_at_ = std::max<uint32_t>(64, borrowed_native_blocks_ * 2);
}

// The guest keeps a literal whose block this side holds no reference to. A
// block in its caller's frame is copied now, while the frame is there to
// copy from; one on the heap is retained, if it is still there. The literal
// stands for that reference from here on, for good, as the literal of any
// other host block does.
void ObjCBridge::keepUnownedNativeBlock(uint32_t literal) {
    auto it = native_blocks_.find(literal);
    if (it == native_blocks_.end()) return;
    NativeBlockStandIn& entry = it->second;
    if (entry.scoped) {
        void* frame = entry.block;
        void* kept = Block_copy(frame);
        if (!kept) return;
        // The frame address names nothing any more: the next block built
        // there is another block.
        auto at = native_block_addrs_.find(frame);
        if (at != native_block_addrs_.end() && at->second == literal)
            native_block_addrs_.erase(at);
        entry.block = kept;
        entry.scoped = false;
        native_block_addrs_[kept] = literal;
    } else if (entry.weak) {
        // The reference the weak load hands over is the one that is kept. A
        // block that has gone cannot be: the literal stays as it is, and a
        // call through it is refused.
        bool retained = false;
        if (!liveNativeBlock(entry, &retained)) return;
        objc_storeWeak(static_cast<id*>(entry.weak), nil);
        delete static_cast<id*>(entry.weak);
        entry.weak = nullptr;
        --borrowed_native_blocks_;
    } else {
        return;
    }
    --unowned_native_blocks_;
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 10) {
        NSLog(@"ios32: the guest keeps a block its caller passed (literal %#x); it is "
              @"the guest's from here on",
              literal);
    }
}

// The call a frame's blocks were passed for has returned. A literal the
// guest kept stands for the copy and stays. Any other is forgotten, with its
// frame address, so neither can be matched again; the literal's bytes stay
// where they are, marked, and a call through one is refused where it lands
// (see _ios32_native_block) rather than made into a frame that is gone.
void ObjCBridge::endNativeBlockScope(const std::vector<uint32_t>& made) {
    for (uint32_t literal : made) {
        auto it = native_blocks_.find(literal);
        if (it != native_blocks_.end() && it->second.scoped) forgetNativeBlock(literal);
    }
}

// The guest's own ledger against a host object.
//
// The handle and shell tables hold references for the life of the session --
// that is what keeps a token the guest is holding from becoming a dangling
// pointer -- and the guest's releases do not have to balance its retains for
// that to be true. An object reaches it through paths that never retain (a
// nib outlet written straight into an ivar, a property getter, an argument to
// a callback) and leaves through ones that release. Every one of those was
// landing on the framework's own object: a settings screen released UIKit's
// UITableView to death and then sent it reloadData.
//
// So a release may only reach a host object where the guest has a reference
// of its own to give back. Counted rather than floored at a retain count,
// because the count is UIKit's as much as anyone's: a view installed in a
// hierarchy is held several times over, and a guest release that steals one
// of those is not noticed until the hierarchy lets go.
//
// Which makes the ledger the only record of what the guest holds, and it has
// to be told about every reference the guest takes, by whatever path. When
// the session ends, releaseHandles gives back the tables' references and then
// the ledger's -- which is what lets an object the guest was still holding go
// with the session rather than with the process. A reference taken by a path
// that does not write here is one the guest can never give back (its release
// is declined) and one the session cannot give back for it (nothing says it
// was taken), so it is held until the process exits. They were most of what
// a session left behind: the reference every +alloc, -copy and +new hands its
// caller, a retaining property's and objc_storeStrong's, a block's capture,
// CFRetain's -- a guest could leave seven hundred objects a session that way, each
// with what it held. All of those write here now. Only host objects are
// counted; see ledgered.
void ObjCBridge::guestTookReference(const void* obj) {
    if (!obj) return;
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    ++guest_owed_[obj];
    // And the releases declined before it are no longer held against the
    // count the guest reads: it has a reference of its own again, and the
    // next -retainCount says what is there. See guestRetainCount.
    if (!guest_declined_.empty()) guest_declined_.erase(obj);
}

// A handle, a shell, or a stand-in -- the three ways a host object is named to
// the guest. The stand-ins were left out at first and were the one that
// mattered: a guest block the guest messages is answered by an
// Ios32OpaqueSwiftObject, a retaining property that is handed a block stores
// the block and retains nothing, and the same property's next assignment
// released "the old value" -- which objectFor answered with the stand-in, whose
// only reference was the map's. A guest could free one that way at every session,
// and the dictionary still holding it took the launcher down when the session's
// handles were given back. Counted here, that release is declined.
bool ObjCBridge::ledgered(uint32_t word) const {
    if (!word) return false;
    if (isHandle(word) || shell_objects_.count(word)) return true;
    // And the image's own constant strings. On a phone a literal is immortal
    // and a release of one is nothing, so an app of this age that releases
    // one it never retained -- `s = @"default"; ... [s release];` -- was never
    // told. Here a literal is an NSString made at boot with one reference,
    // the map's, and that release frees it; the map releases it again when the
    // session gives its literals back. Counted, a release the guest never
    // earned is declined, which is what immortal means. Read without a lock for
    // the reason objectFor reads it so: the map is filled before the guest runs
    // and emptied after it can no longer.
    if (image_objects_.count(word)) return true;
    if (!any_swift_proxy_.load(std::memory_order_acquire)) return false;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    // Not the stand-in of an instance laid out the guest's way, whose count is
    // the guest's own: see standInForFixedLayout.
    auto p = swift_proxies_.find(word);
    return p != swift_proxies_.end() && !counted_stand_ins_.count(p->second);
}

void ObjCBridge::guestHandedOverReference(uint32_t word) {
    if (!ledgered(word)) return;
    if (void* obj = objectFor(word)) guestMayRelease(obj);
}

// The answer of a function under the Create Rule. Only what is an object -- a
// handle is also how the guest is given an opaque pointer that is not one, an
// AudioQueue's timeline or a CGPDF page -- and never a class.
void ObjCBridge::guestOwnsCreated(uint32_t word) {
    if (!ledgered(word)) return;
    id obj = (id)objectFor(word);
    if (!obj || !messageable(obj) || object_isClass(obj)) return;
    guestTookReference(obj);
}

// A pool the guest has finished with, by a -release that must not pop it.
//
// Its -release is its -drain -- Foundation pops the pool's boundary and
// everything above it -- and that is let through only where the boundary is
// sure to be there still; see guestPoolReleasePopsHere. A boundary pushed on
// one host thread and popped from another, or popped after the host has gone
// past it, is the runtime's fatal "Invalid or prematurely-freed autorelease
// pool". Declined, it stays where it was pushed and the host's own drain takes
// it and what is above it.
//
// But the object was being left behind with it, and with its handle's reaper:
// a guest that opens one a frame leaves nine hundred a session, every one alive
// when the process ends. object_dispose takes the object and nothing else -- it
// runs no -dealloc, so it pops nothing -- and the boundary it leaves on the
// stack is popped by the next drain as before; measured on this Foundation,
// which keeps no list of its pool objects. The reaper goes with the object's
// associations, which is what clears the handle.
void ObjCBridge::disposeOfGuestPool(void* pool) {
    if (!pool) return;
    {
        std::lock_guard<std::mutex> lock(guest_pools_mutex_);
        guest_pools_.erase(pool);
    }
    object_dispose((id)pool);
}

namespace {
// Which call into the guest this host thread is inside, innermost last, each
// named by a serial no other call is given; 0 outside every one. See
// ObjCBridge::guestPoolIsOpenHere.
thread_local std::vector<uint64_t> t_guest_entries;
std::atomic<uint64_t> g_guest_entry_serial{0};

struct GuestEntry {
    GuestEntry() { t_guest_entries.push_back(++g_guest_entry_serial); }
    ~GuestEntry() { t_guest_entries.pop_back(); }
    GuestEntry(const GuestEntry&) = delete;
    GuestEntry& operator=(const GuestEntry&) = delete;
};

uint64_t currentGuestEntry() {
    return t_guest_entries.empty() ? 0 : t_guest_entries.back();
}

// The watched object a reference to which guestMayRelease has just counted
// off on this thread, or null, and whether it was the last the guest had. See
// ObjCBridge::guestLetGoOfItsLast.
thread_local const void* t_gave_back_watched = nullptr;
thread_local bool t_gave_back_last = false;
// The object whose last counted reference guestMayRelease has just taken off
// on this thread, watched or not, or null. Read once, by the release that
// goes on to the object: see ObjCBridge::guestGaveBackWhatItMade.
thread_local const void* t_gave_back_last_of = nullptr;
}  // namespace

void ObjCBridge::noteGuestPoolMade(const void* pool) {
    static std::atomic<uint64_t> order{0};
    std::lock_guard<std::mutex> lock(guest_pools_mutex_);
    guest_pools_[pool] = GuestPoolMade{(const void*)pthread_self(),
                                       currentGuestEntry(), ++order};
}

// Whether a pool of the guest's can be drained here: popped to its boundary
// and freed, which is what -drain is.
//
// A boundary is on the stack of the host thread that pushed it for as long as
// the call into the guest it was pushed in has not returned. Once that call
// has, the host is free to pop past it, and UIKit does at the end of every
// turn of the run loop -- and a pop to a boundary that has gone is objc4's
// "autorelease pool page corrupted", fatal in the host. A guest that makes its
// pool in main(), keeps it in a global, and sends it -drain at the end of every
// frame from inside -layoutSubviews takes the launcher down on its first frame.
//
// A pool made anywhere else is not drained. The send is answered and the
// object kept, because the guest that does this sends the same one -drain
// again next frame. What the guest autoreleased meanwhile went into the
// host's innermost pool, which the host drains at the end of the turn: what
// the guest asked for, a turn later. A pool this side never saw made is let
// through, as every pool was before.
bool ObjCBridge::guestPoolIsOpenHere(const void* pool) {
    std::lock_guard<std::mutex> lock(guest_pools_mutex_);
    auto it = guest_pools_.find(pool);
    if (it == guest_pools_.end()) return true;
    const GuestPoolMade made = it->second;
    if (made.thread != (const void*)pthread_self() ||
        made.entry != currentGuestEntry()) {
        return false;
    }
    // Drained, it takes every pool made after it on this thread as well.
    for (auto j = guest_pools_.begin(); j != guest_pools_.end();) {
        if (j->second.thread == made.thread && j->second.order >= made.order) {
            j = guest_pools_.erase(j);
        } else {
            ++j;
        }
    }
    return true;
}

// A pool that has gone, by its handle: drained, or popped by its -release.
//
// On a device the object outlived either -- Foundation kept its pools in a
// per-thread cache -- and what the guest sent it next was answered: the
// -release after a -drain, and the -drain of the frame after that from a
// render thread that makes one pool, drains it at the end of every frame and
// never releases it. So the record is kept for as long as the guest may ask,
// which is until the -release, and a handle's number is never given to
// another object. At the cap the record longest unasked is dropped, not all
// of them: cleared, the pool of a loop that has run for hours went with the
// rest and its next -drain was a send to a dead handle.
void ObjCBridge::noteDrainedPool(uint32_t handle) {
    auto it = drained_pools_.find(handle);
    if (it != drained_pools_.end()) {
        drained_pool_order_.splice(drained_pool_order_.end(), drained_pool_order_, it->second);
        return;
    }
    while (drained_pools_.size() >= kDrainedPoolsKept && !drained_pool_order_.empty()) {
        drained_pools_.erase(drained_pool_order_.front());
        drained_pool_order_.pop_front();
    }
    drained_pool_order_.push_back(handle);
    drained_pools_[handle] = std::prev(drained_pool_order_.end());
}

bool ObjCBridge::drainedPoolAsked(uint32_t handle, bool release) {
    auto it = drained_pools_.find(handle);
    if (it == drained_pools_.end()) return false;
    if (release) {
        drained_pool_order_.erase(it->second);
        drained_pools_.erase(it);
    } else {
        drained_pool_order_.splice(drained_pool_order_.end(), drained_pool_order_, it->second);
    }
    return true;
}

// A pool's -release that is let through to the pool, and so pops it.
//
// Declined everywhere (disposeOfGuestPool), a pool's -release freed the pool
// object and left what the guest autoreleased into it to the host's own next
// drain. On a thread of the guest's own that is the end of the thread:
// hostedThreadMain runs the whole of one inside a single pool, so a thread that
// opens a pool, works, and releases it, round and round for as long as the guest
// runs -- which is how a thread of this era is written -- gave nothing back until
// it ended. A draw thread that makes a UIImage a frame that way kept every
// frame's picture. On the main thread it is the end of the turn, and a game that
// turns the run loop itself, once a frame from a loop of its own, never comes to
// the end of the turn it was started in. Such a loop opens a pool a frame and
// releases it, and nothing it autoreleased went before the game did: a score
// library's page, faded out by a controller that lets go of itself as the fade
// ends, was in there with the animation's own notice, and its panel stayed over
// the game for good.
//
// So where the pop is known to be safe, the release is the pop a device made
// of it. That is the test a -drain has to pass (guestPoolIsOpenHere), asked
// more strictly: a pool this side saw made, on this host thread, in this call
// into the guest. Every other -release is disposed of as before.
// IOS32_POOL_RELEASE=0 disposes of them all.
bool ObjCBridge::guestPoolReleasePopsHere(const void* pool, const void* cls, uint32_t handle) {
    static Class const pool_class = objc_getClass("NSAutoreleasePool");
    if (!pool || !classDescendsFrom(cls, pool_class)) return false;
    static const bool on = [] {
        const char* v = getenv("IOS32_POOL_RELEASE");
        return !(v && v[0] == '0');
    }();
    if (!on) return false;
    {
        std::lock_guard<std::mutex> lock(guest_pools_mutex_);
        auto it = guest_pools_.find(pool);
        if (it == guest_pools_.end()) return false;
        const GuestPoolMade made = it->second;
        if (made.thread != (const void*)pthread_self() || made.entry != currentGuestEntry())
            return false;
        // Popped, it takes every pool made after it on this thread with it;
        // a -release of one of those finds no record and is disposed of.
        for (auto j = guest_pools_.begin(); j != guest_pools_.end();) {
            if (j->second.thread == made.thread && j->second.order >= made.order) {
                j = guest_pools_.erase(j);
            } else {
                ++j;
            }
        }
        // The object goes with the pop, and a second -release finds a handle
        // with nothing behind it; see drained_pools_.
        noteDrainedPool(handle);
    }
    if (pool_releases_popped_.fetch_add(1, std::memory_order_relaxed) == 0) {
        NSLog(@"ios32: a pool the guest made is popped by its -release, as on a device");
    }
    return true;
}

// After a send whose selector's family says what the answer is worth; see
// selectorFamily. An alloc, copy, mutableCopy or new answers with a reference
// the guest now owns. An init consumed the one the guest had on its receiver
// and answers with one in its place -- the same object as a rule, and then
// nothing changes, but a class cluster's placeholder answers with a different
// one, and an initialiser that fails answers nil having released its receiver.
//
// Only host objects, and only on the answer a host method gave: msgSend calls
// this after a send that returned to its caller, never one that went into a
// guest method, which is guest code answering for itself. A pool is not
// written down: its -release is declined either way, for the reason
// disposeOfGuestPool gives.
void ObjCBridge::noteOwnedResult(uint32_t receiver, uint32_t result,
                                 bool init_family) {
    auto hostObject = [&](uint32_t word) -> id {
        if (!ledgered(word)) return nil;
        id obj = (id)objectFor(word);
        if (!obj || !messageable(obj) || object_isClass(obj)) return nil;
        // Nor the placeholder a dispatch class's +allocWithZone: answers with.
        // It is the process's, and every alloc wrote one more reference into
        // the ledger that the session's end then gave back: by the restart it
        // had been released past its last, and a second launch died in this
        // very function reading the freed object's class.
        if (obj == (id)osObjectPlaceholder()) return nil;
        return obj;
    };
    if (!init_family) {
        id made = hostObject(result);
        if (!made) {
            watchWindowOfTheGuestsOwn(result);
            return;
        }
        static Class pool_class = objc_getClass("NSAutoreleasePool");
        if (classDescendsFrom(nativeClassOf(made), pool_class)) {
            noteGuestPoolMade(made);
            return;
        }
        guestTookReference(made);
        // A window the guest makes is watched for the release that gives
        // this reference back last; see guestLetGoOfItsLast.
        static Class window_class = objc_getClass("UIWindow");
        if (window_class && classDescendsFrom(nativeClassOf(made), window_class))
            watchForLastReference(made);
        return;
    }
    if (result == receiver) return;
    // The receiver an init consumed is looked up by its address and never
    // read: an initialiser that answers another object, or nil, has released
    // it, and it may be gone by now. -[NSManagedObject initWithContext:] on a
    // guest's subclass answered a different object, and reading the first word
    // of the freed receiver -- malloc's own scrambled free-list pointer by then
    // -- as an isa took the launcher down in class_isMetaClass. The ledger only
    // needs the pointer.
    if (!ledgered(receiver)) return;
    const void* consumed = objectFor(receiver);
    if (!consumed || consumed == osObjectPlaceholder() || !guestMayRelease(consumed)) return;
    if (id made = hostObject(result)) guestTookReference(made);
}

// After any other send that came straight back with an object the guest had
// never had: it was shown one, and owns nothing of it. From then on the ledger
// is whole for that object whatever its class, because each way the guest has
// of taking a reference of its own -- -retain, CFRetain, a copy, a Create
// function that answers with the same object -- is written down. What it says
// is used by declinesUnownedRelease.
//
// Of an object whose handle was made anywhere else nothing is known: a
// function that leaves one through a pointer it was given, as
// CFStreamCreateBoundPair does, hands over a reference no ledger heard of.
void ObjCBridge::noteShownResult(uint32_t result) {
    if (!isHandle(result)) return;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    const uint32_t i = (result - kHandleBase) / kHandleStride;
    if (i < objects_shown_.size()) objects_shown_[i] = 1;
}

bool ObjCBridge::onlyShown(const void* obj) const {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto it = handles_.find(const_cast<void*>(obj));
    if (it == handles_.end() || !isHandle(it->second)) return false;
    const uint32_t i = (it->second - kHandleBase) / kHandleStride;
    return i < objects_shown_.size() && objects_shown_[i];
}

bool ObjCBridge::guestMayRelease(const void* obj) {
    t_gave_back_last_of = nullptr;
    if (!obj) return false;
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    auto it = guest_owed_.find(obj);
    if (it == guest_owed_.end() || it->second == 0) return false;
    // Whether that was a reference to an object watched for its last, and
    // whether it was the last, left for the caller that knows which kind of
    // release it is letting through; see guestLetGoOfItsLast.
    t_gave_back_watched = nullptr;
    const bool last = --it->second == 0;
    if (last) guest_owed_.erase(it);
    if (last) {
        t_gave_back_last_of = obj;
        // Looked at again at the end of the turn; see sweepTransientHandles.
        std::lock_guard<std::mutex> let_go(let_go_mutex_);
        let_go_.push_back(obj);
        any_let_go_.store(true, std::memory_order_release);
    }
    if (!watched_for_last_.empty() && watched_for_last_.count(obj)) {
        t_gave_back_watched = obj;
        t_gave_back_last = last;
    }
    return true;
}

void ObjCBridge::watchForLastReference(const void* obj) {
    if (!obj) return;
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    watched_for_last_.insert(obj);
}

// The guest's last reference to an object it made, given back.
//
// On a device that is the object's end, and for most objects the end is
// nothing anyone sees. Here it is not yet the end: the handle table holds
// what the guest made until the turn is over (see heldForATurn), and a scene
// of today's holds a window that is on the screen, so the release that would
// have deallocated a window leaves it standing.
// What a device showed of that -dealloc is done here instead, for the objects
// watched for it -- see takeDownWindowLetGo, the only one there is.
//
// The ledger is what says it was the last, and it only counts what the guest
// took through this bridge. So only an object the guest made itself is
// watched: its +alloc is in the ledger from the first, where a window out of
// a nib is held by references the ledger never heard of and a retain and a
// release of it would read here as the last one going. And only a release
// that reaches the object now; see guestLeftItToAPool for the other kind.
//
// Once for each object: it is no longer watched after, and a guest that goes
// on to retain and release a window it showed again is not told twice.
void ObjCBridge::guestLetGoOfItsLast(const void* obj) {
    if (!obj) return;
    // The last the ledger had of it, by a release on its way to the object:
    // the table's own references go with it, or follow at the end of the turn
    // where the object is one that holds nothing (tableLetsGoWithTheGuest).
    const bool last_counted = t_gave_back_last_of == obj;
    t_gave_back_last_of = nullptr;
    if (last_counted) guestGaveBackWhatItMade(obj);
    if (last_counted) tableLetsGoWithTheGuest(obj);
    if (t_gave_back_watched != obj) {
        // Not the ledger's: an instance of the guest's own, if it is one
        // that is watched.
        if (!instanceGaveBack(obj, false)) return;
    } else {
        t_gave_back_watched = nullptr;
        if (!t_gave_back_last) return;
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        if (!watched_for_last_.erase(obj)) return;
        // Taken again in between, by a callback on this thread: not the last.
        if (guest_owed_.count(obj)) {
            watched_for_last_.insert(obj);
            return;
        }
    }
    last_references_let_go_.fetch_add(1, std::memory_order_relaxed);
    takeDownWindowLetGo(const_cast<void*>(obj));
}

// The same watch for a window of a class of the guest's own.
//
// An instance of a guest class is made in the guest's window with a count of
// its own, and the ledger does not count it (see ledgered): the guest's
// retains and releases go straight to the object, and its last release is
// its -dealloc. Not a window's, though. This side retains every window it
// adopts and UIKit holds one that is shown, so the release that deallocated
// the window on a device leaves it here with those references and nothing to
// say the guest's are gone. And a library's panel is exactly such a window:
// a class of its own, made with +alloc, released at the end of its fade.
//
// So the guest's references to it are counted here, from the one its +alloc
// gave: one more for each the guest takes, by a -retain, objc_retain,
// CFRetain, a retaining property, a strong or a weak variable or a block's
// capture -- every place that tells the ledger of a host object's tells this
// of a guest's -- and one fewer for each release that reaches it at once.
// The release that takes that count to nothing is the last, and an
// -autorelease ends the watch, as it does for the ledger's
// (guestLeftItToAPool).
//
// The two ways to be wrong are not alike. A release this never hears of only
// leaves the window standing, as every window was. A retain it never hears
// of would take a window down that the guest still holds, so a class that
// answers -retain, -release or -autorelease itself is not watched at all:
// what its counts mean is its own business.
void ObjCBridge::watchInstanceForLastReference(const void* obj) {
    if (!obj) return;
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    WatchedInstance* slot = nullptr;
    for (WatchedInstance& w : watched_instances_) {
        const void* has = w.obj.load(std::memory_order_relaxed);
        if (has == obj) {
            slot = &w;
            break;
        }
        if (!has && !slot) slot = &w;
    }
    // More windows of the guest's own at once than there is room for: the
    // rest are left as they always were.
    if (!slot) return;
    slot->refs.store(1, std::memory_order_relaxed);
    slot->obj.store(obj, std::memory_order_release);
    any_watched_instances_.store(true, std::memory_order_release);
}

void ObjCBridge::guestInstanceRetained(const void* obj) {
    if (!obj || !any_watched_instances_.load(std::memory_order_relaxed)) return;
    for (WatchedInstance& w : watched_instances_) {
        if (w.obj.load(std::memory_order_acquire) != obj) continue;
        w.refs.fetch_add(1, std::memory_order_relaxed);
        return;
    }
}

// Whether a release of a watched instance was the last the guest had; the
// watch ends there, and with a release into a pool at any count.
bool ObjCBridge::instanceGaveBack(const void* obj, bool to_a_pool) {
    if (!obj || !any_watched_instances_.load(std::memory_order_relaxed)) return false;
    for (WatchedInstance& w : watched_instances_) {
        if (w.obj.load(std::memory_order_acquire) != obj) continue;
        if (!to_a_pool && w.refs.fetch_sub(1, std::memory_order_relaxed) > 1) return false;
        w.obj.store(nullptr, std::memory_order_release);
        return !to_a_pool;
    }
    return false;
}

// What a guest's +alloc answered, where it is no host object: a window of a
// class of the guest's own is watched from its first reference. See
// watchInstanceForLastReference.
void ObjCBridge::watchWindowOfTheGuestsOwn(uint32_t word) {
    static Class window_class = objc_getClass("UIWindow");
    if (!window_class || !word || ledgered(word)) return;
    id obj = (id)objectFor(word);
    if (!obj || !messageable(obj) || object_isClass(obj)) return;
    if (!classDescendsFrom(nativeClassOf(obj), window_class)) return;
    if (guestImplements(obj, "retain") || guestImplements(obj, "release") ||
        guestImplements(obj, "autorelease"))
        return;
    watchInstanceForLastReference(obj);
}

// An -autorelease gives the count back to the ledger as a release does, but
// the reference is a pool's until the pool drains, and the ledger is not told
// when that is. After one, the count here running out no longer says the
// device's has: a guest that makes a window, autoreleases it, shows it, and
// retains and releases it on the way is not done with it. So a watched object
// the guest autoreleases, at any count, is no longer watched, and its last
// reference goes unnoticed as every window's did before.
void ObjCBridge::guestLeftItToAPool(const void* obj) {
    // Left to a pool, not let go: what is given back once the guest lets go
    // of it (guestGaveBackWhatItMade) the table keeps.
    const bool last_counted = t_gave_back_last_of == obj;
    t_gave_back_last_of = nullptr;
    if (!obj) return;
    if (last_counted) tableLetsGoWithTheGuest(obj);
    if (t_gave_back_watched != obj) {
        instanceGaveBack(obj, true);
        return;
    }
    t_gave_back_watched = nullptr;
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    watched_for_last_.erase(obj);
}

// What a guest is told an object's retain count is.
//
// It was told the truth, and the truth has this bridge's references in it. The
// handle table holds two of every host object it names (see handleFor), a
// shell's table two more, and the guest's -release reaches the object only
// while the ledger has a reference of the guest's to give back. So the count
// of a dictionary the guest had just made with +alloc and -init read three,
// and two once the guest had released it -- and stayed two, the release after
// that being declined. Code of the era reads the count and acts on it. A
// guest can end a screen with
//
//     [d release]; while ([d retainCount] > 1) [d release]; [d release];
//
// which on the device of its day goes round no times at all, and here went
// round for ever: the main thread sent -retainCount and -release some hundreds
// of millions of times and never returned to its run loop.
//
// So the references that are this side's are taken off first:
//
//   * the handle table's two, where the entry still holds them -- an entry the
//     turn's sweep gave back (see takeTransientAgain) holds none, and neither
//     does a pool's;
//   * a shell's two (guestShellFor);
//   * the one a stand-in's map holds of the stand-in (swiftProxyFor), but
//     for a counted one, whose map's reference is the guest's +alloc
//     (standInForFixedLayout).
//
// The references held for a static initialiser (held_for_initialisers_) are of
// objects in the guest window, which are not the ledger's and never reach
// here. A reference an autorelease pool is still to give back is in the count
// on a device too, and stays in it.
//
// And then the releases that were declined, since the guest took its last
// reference: each is one the guest believes happened. That is what ends the
// loop above whatever today's frameworks hold of the object on top of what
// the frameworks of 2009 held -- every turn of it either reaches the object or
// is counted here, so the answer falls by one a turn until it is one.
//
// Never below one: an object that can be asked has a reference. And what is
// never deallocated -- a constant string of the image's, a tagged pointer, a
// framework's singleton, whose count today is a number near 2^63 -- answers
// UINT32_MAX, which is what a 32-bit device answered for it and what a
// truncated 64-bit count would only sometimes be.
uint32_t ObjCBridge::guestRetainCount(uint32_t word, const void* obj, unsigned long real) {
    if (image_objects_.count(word) || real >= (1ul << 30)) return UINT32_MAX;
    unsigned long ours = 0;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto held_at = [&](uint32_t handle) {
            if (!isHandle(handle)) return false;
            const uint32_t i = (handle - kHandleBase) / kHandleStride;
            return i < objects_.size() && objects_[i] == obj &&
                   i < objects_retained_.size() && objects_retained_[i] != 0;
        };
        // The entry the object is filed under, and the one the guest named it
        // by where that is another: one object can come to be named by two.
        auto it = handles_.find(const_cast<void*>(obj));
        const uint32_t filed = it == handles_.end() ? 0 : it->second;
        if (filed && held_at(filed)) ours += 2;
        if (word != filed && held_at(word)) ours += 2;
        // And the one kept of an object held to the last; see sweepLastHeld.
        if (filed && isHandle(filed) && !last_held_.empty() &&
            last_held_.count((filed - kHandleBase) / kHandleStride)) {
            ours += 1;
        }
        // A counted one's is the guest's +alloc, and stays in the answer.
        if (any_swift_proxy_.load(std::memory_order_acquire)) {
            auto p = swift_proxies_.find(word);
            if (p != swift_proxies_.end() && p->second == obj && !counted_stand_ins_.count(obj))
                ours += 1;
        }
    }
    if (object_shells_.count(obj)) ours += 2;
    unsigned long declined = 0;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        auto it = guest_declined_.find(obj);
        if (it != guest_declined_.end()) declined = it->second;
    }
    const unsigned long off = ours + declined;
    return real > off ? static_cast<uint32_t>(real - off) : 1u;
}

// A release the ledger had nothing for, declined: counted against the object
// where the guest's next -retainCount is to show it, and said.
//
// Said by class. It was said twenty times a process and no more, and a guest
// whose launch declines twenty had used the lines up before the loop
// guestRetainCount describes began: hundreds of millions of declined releases
// of one dictionary left nothing in the log at all. The first three of each
// class are written out as they were; after that the class is only counted,
// and a heartbeat that finds the main thread away from its run loop says how
// many more each class had since the one before (reportDeclinedReleases), as
// the session's end says how many there were in all.
void ObjCBridge::noteDeclinedRelease(const void* obj, const char* cls, const char* how,
                                     uint32_t word, bool counted) {
    uint64_t nth = 0;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        if (counted && obj) ++guest_declined_[obj];
        if (!cls) return;
        // A bound on the names kept, which are the guest's to make up.
        auto it = declined_by_class_.find(cls);
        if (it == declined_by_class_.end()) {
            if (declined_by_class_.size() >= 512) cls = "(other classes)";
            it = declined_by_class_.try_emplace(cls).first;
        }
        nth = ++it->second.count;
    }
    if (nth > 3) return;
    // Which of ledgered's kinds the word is, because the answer is half of
    // what a decline means: a guest-heap address that is a shell is a host
    // object, and one that is not is the guest's own instance under a word
    // some table still remembers.
    const char* kind = isHandle(word) ? "a handle"
                       : shell_objects_.count(word) ? "a shell"
                       : image_objects_.count(word) ? "an image object"
                                                    : "a stand-in";
    NSLog(@"ios32: a guest %s%s of %s %#x (%s) is one it never took; declined%s",
          how && *how == 'o' ? "" : "-", how ? how : "release", cls, word, kind,
          nth == 3 ? "; more for this class are counted and not said" : "");
}

void ObjCBridge::reportDeclinedReleases() {
    std::vector<std::pair<uint64_t, std::string>> more;
    uint64_t in_all = 0;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        for (auto& [name, d] : declined_by_class_) {
            in_all += d.count;
            // The first lines said themselves.
            const uint64_t was = d.reported < 3 ? 3 : d.reported;
            if (d.count > was) more.emplace_back(d.count - was, name);
            d.reported = d.count;
        }
    }
    if (more.empty()) return;
    std::sort(more.rbegin(), more.rend());
    std::string top;
    for (size_t i = 0; i < more.size() && i < 6; ++i) {
        top += (i ? ", " : "") + std::to_string(more[i].first) + " more declined for " +
               more[i].second;
    }
    NSLog(@"ios32:   releases the guest never took, since the last said: %s "
          @"(%llu in all, %zu classes)",
          top.c_str(), (unsigned long long)in_all, more.size());
}

// A guest run loop source's perform, which is the source's whole purpose.
void ObjCBridge::GuestRunLoopSource::performGuest(void* record) {
    auto* s = static_cast<GuestRunLoopSource*>(record);
    if (!s->perform) return;
    std::string why;
    if (!s->bridge->callGuestPointer(s->perform, {s->info}, {}, nullptr, &why)) {
        NSLog(@"ios32: a run loop source's perform FAILED: %s", why.c_str());
    }
}

// Asked of the source's context, which CoreFoundation copies out under the
// source's own lock and nothing else. The bridge gives every source it makes a
// context of version 0, whatever version the guest's was. None is one with
// IOS32_CF_CONTEXT_HOLD=0, which keeps them all for the session as before.
bool ObjCBridge::isGuestsOwnRunLoopSource(const void* obj) {
    if (!obj || !guestInfoHoldOn() || CFGetTypeID((CFTypeRef)obj) != CFRunLoopSourceGetTypeID())
        return false;
    CFRunLoopSourceContext context{};
    CFRunLoopSourceGetContext((CFRunLoopSourceRef)obj, &context);
    return context.version == 0 && context.perform == &GuestRunLoopSource::performGuest;
}

// The objects the ledger is whole for: every way the guest comes to own a
// reference to one is written down, so "nothing owed" means the guest holds
// none, and not that it was handed one unheard.
//
// CoreGraphics' own. One is made by a function of its family under the Create
// Rule (answersOwnedCFObject, with the two Core Text functions that answer
// one), by a method in an owning family (selectorFamily, with Core Image's
// -createCGImage:fromRect:), or it is retained -- CFRetain, the type's own
// retain, -retain -- and each of those tells the ledger. None is handed over
// through a pointer argument. Everything else is left as it was: Core Video's
// buffers and Security's keys are made through pointer arguments nothing
// writes down, and the families nobody has read are not guessed at.
//
// And a run loop source the guest made with CFRunLoopSourceCreate, whose
// callbacks are its own (isGuestsOwnRunLoopSource). That function answers
// under the Create Rule and the ledger hears of it like any other, as it hears
// of a CFRetain or a -retain of one, and nothing else hands the guest a
// reference to such a source: the sources a socket, a descriptor, a port or the
// proxy configuration's stand-in answer with are not this kind. It is here
// because its end is
// the guest's business: CoreFoundation calls the context's release when the
// source is deallocated, and only then, and that release is the guest's own
// function (see guest_info_hold.h). Kept for the session by the handle table,
// as every object of CoreFoundation's own class is but these, it never was,
// so a guest whose release frees the info leaked it, and one that
// counts on it never heard. Whole, it is given back at the end of the turn in
// which the guest let go of its last reference (givenBackOnceLetGo), and a
// CFRelease of one the guest holds no reference of is declined.
//
// Told by the type, since a CoreGraphics object has no class of its own: all
// of them are __NSCFType, which is asked first so that nothing else -- a
// proxy, a guest's stand-in -- is asked what type it is. The class is read off
// a colour space of this side's own (runtime_classes.h), not asked for by name.
bool ObjCBridge::ledgerIsWholeFor(const void* obj) {
    if (!obj) return false;
    static const Class cf_type = ios32::plainCFTypeClass();
    if (!cf_type || object_getClass((id)obj) != cf_type) return false;
    if (isGuestsOwnRunLoopSource(obj)) return true;
    static const CFTypeID kinds[] = {
        CGImageGetTypeID(),        CGColorGetTypeID(),        CGColorSpaceGetTypeID(),
        CGContextGetTypeID(),      CGPathGetTypeID(),         CGGradientGetTypeID(),
        CGFontGetTypeID(),         CGDataProviderGetTypeID(), CGDataConsumerGetTypeID(),
        CGLayerGetTypeID(),        CGPatternGetTypeID(),      CGShadingGetTypeID(),
        CGFunctionGetTypeID(),     CGPDFDocumentGetTypeID(),  CGPDFPageGetTypeID(),
    };
    const CFTypeID type = CFGetTypeID((CFTypeRef)obj);
    for (CFTypeID k : kinds) {
        if (type == k) return true;
    }
    return false;
}

// A release the ledger found nothing owed for, through CFRelease or a type's
// own. The caller has asked guestMayRelease and been told no.
//
// Such a release was let through, always: a reference CGImageCreate answered
// with was the guest's without the ledger having heard of it, and declining
// its release would have kept every picture a guest made. But let through, a
// release of a reference the guest was only shown takes somebody else's. A
// guest can end every texture load with CGImageRelease([image CGImage]) and never
// release the UIImage: on a phone the UIImage lives for ever and nothing is
// seen, and here the session's end gave the UIImage back, and its dealloc
// released a CGImage that had gone with the handle table's references -- the
// launcher died in objc_release after the app was already closed.
//
// Declined, then, where the ledger is whole for the object (ledgerIsWholeFor),
// which is what -release has always been given; see the gate in msgSend. And
// for one of any kind the guest has only as the answer of a send (onlyShown).
// Sound code of the era opens a file by a URL it was lent and lets go of it,
//   CFURLRef url = (CFURLRef)[NSURL fileURLWithPath:path]; ...; CFRelease(url);
// with the retain left out that the sample it was copied from had. Let
// through, the pool's release was the one that freed the URL and the table's
// went to a freed object, which ended the launcher as the game came up. A
// reference the guest did own that was never written down is one it can no
// longer give back, and the object stays until the process ends: a leak, where
// the other mistake is a freed object somebody still holds. Counted both ways,
// and the first few said, so that a session's log shows how often.
bool ObjCBridge::declinesUnownedRelease(const void* obj, const char* through, uint32_t from) {
    if (!obj || !messageable(obj)) return false;
    const bool typed = through && strcmp(through, "_CFRelease") != 0;
    const bool whole = ledgerIsWholeFor(obj);
    if (!whole && !onlyShown(obj)) {
        if (typed) unowned_typed_releases_passed_.fetch_add(1, std::memory_order_relaxed);
        return false;
    }
    if (unowned_releases_declined_.fetch_add(1, std::memory_order_relaxed) < 6) {
        // The type of CoreFoundation's own, and the class of anything else.
        CFStringRef kind = whole ? CFCopyTypeIDDescription(CFGetTypeID((CFTypeRef)obj))
                                 : CFStringCreateWithCString(nullptr, object_getClassName((id)obj),
                                                             kCFStringEncodingUTF8);
        NSLog(@"ios32: declined %s of %p (%@, count %ld), which the guest holds no "
              @"reference of, from %#x",
              through && *through == '_' ? through + 1 : "a release", obj,
              (__bridge NSString*)kind, (long)CFGetRetainCount((CFTypeRef)obj), from);
        if (kind) CFRelease(kind);
    }
    // Counted against what CFGetRetainCount answers next; said above.
    noteDeclinedRelease(obj, nullptr, nullptr, 0, true);
    return true;
}

bool ObjCBridge::isRegisteredClassAddress(const void* cls) {
    return isRegisteredClass(cls);
}

// Which containers hold plain pointers, told by the CF constructor that made
// one and read by the guard that would otherwise refuse what goes into it.
//
// Nothing about a `__NSCFArray` says afterwards which kind it is -- the
// callbacks are CoreFoundation's own business and there is no way to ask -- so
// the answer has to be kept from the one moment it is visible. See
// _CFArrayCreateMutable in cg_bridge.mm.
//
// And forgotten when the container goes. An address is all the entry has, and
// the allocator hands a freed one straight back: a guest builds a plain-keyed
// CFDictionary, lets it go, and is given an NSMutableDictionary in the same
// place -- which inherits "its keys are plain pointers", takes a guest heap
// address as its key unconverted, and retains it, which is a host read of a
// guest address and the end of the launcher. Told by an associated object, the
// same way a handle's death is (see Ios32HandleReaper), and attached outside
// the lock: replacing an association releases the old one, whose notice takes
// the lock itself.
void ObjCBridge::noteHoldsPlainPointers(const void* container, bool keys, bool values,
                                        bool called) {
    if (!container) return;
    const uint8_t sides = (keys ? kPlainKeys : 0) | (values ? kPlainValues : 0) |
                          (called && (keys || values) ? kGuestCalled : 0);
    static const char kReaperKey = 0;
    if (sides && !objc_getAssociatedObject((id)container, &kReaperKey)) {
        Ios32PlainContainerReaper* reaper = [[Ios32PlainContainerReaper alloc] init];
        reaper->reaper_generation = ios32::bridgeGeneration();
        reaper->reaper_container = container;
        objc_setAssociatedObject((id)container, &kReaperKey, reaper, OBJC_ASSOCIATION_RETAIN);
        [reaper release];
    }
    std::lock_guard<std::mutex> held(plain_pointer_containers_mutex_);
    if (sides) plain_pointer_containers_[container] = sides;
    else plain_pointer_containers_.erase(container);
    if (sides) any_plain_containers_.store(true, std::memory_order_relaxed);
}

// AFNetworking's AFPublicKeyForCertificate wraps the certificate it has just
// made as CFArrayCreate(NULL, &cert, 1, NULL) -- null callbacks, a container
// of plain pointers -- and hands that to SecTrustCreateWithCertificates. The
// container holds the guest's word, the certificate's handle, which is right
// for the guest reading it back and is no certificate to Security, which reads
// the word as an object and takes the launcher down in CFGetTypeID. Only when
// every value names an object this side gave out, so a container of real plain
// pointers is never reinterpreted.
const void* ObjCBridge::plainArrayAsObjects(const void* container) {
    if (!container || !holdsPlainPointers(container)) return container;
    CFTypeRef cf = (CFTypeRef)container;
    if (CFGetTypeID(cf) != CFArrayGetTypeID()) return container;
    CFArrayRef array = (CFArrayRef)cf;
    const CFIndex n = CFArrayGetCount(array);
    if (n <= 0) return container;
    std::vector<const void*> objects(static_cast<size_t>(n));
    for (CFIndex i = 0; i < n; ++i) {
        const uintptr_t word = reinterpret_cast<uintptr_t>(CFArrayGetValueAtIndex(array, i));
        if (word > 0xFFFFFFFFu) return container;
        // Any word that names an object this side gave out -- a handle, or a
        // shell, which is how a certificate comes back from
        // SecCertificateCreateWithData: a guest address, and not a handle at
        // all.
        bool an_object = false;
        void* object = tokenFor(static_cast<uint32_t>(word), &an_object);
        if (!object || !an_object) return container;
        objects[static_cast<size_t>(i)] = object;
    }
    CFArrayRef made = CFArrayCreate(nullptr, objects.data(), n, &kCFTypeArrayCallBacks);
    return made ? CFAutorelease(made) : container;
}

// The sends plainContainerSend may answer. Read once per selector, for
// CachedSel::kPlainContainerAsk.
bool ObjCBridge::plainContainerName(const char* name) {
    static const char* const kNames[] = {
        "objectForKey:",
        "objectForKeyedSubscript:",
        "valueForKey:",
        "setObject:forKey:",
        "setObject:forKeyedSubscript:",
        "setValue:forKey:",
        "removeObjectForKey:",
        "allKeys",
        "allValues",
        "allObjects",
        "objectAtIndex:",
        "objectAtIndexedSubscript:",
        "firstObject",
        "lastObject",
        "containsObject:",
        "indexOfObject:",
        "indexOfObjectIdenticalTo:",
        "removeObject:",
        "removeObjectIdenticalTo:",
        "member:",
        "copy",
        "mutableCopy",
        "copyWithZone:",
        "mutableCopyWithZone:",
    };
    for (const char* s : kNames) if (strcmp(name, s) == 0) return true;
    return false;
}

// A container made with null callbacks, asked by a send what the C functions
// are asked by a call.
//
// On a device there is one container and one kind of word in it. CoreFoundation
// was told to compare by the pointer, and -objectForKey: on the toll-free
// bridged dictionary is CFDictionaryGetValue: the key a guest set with
// CFDictionarySetValue(d, CFSTR("message"), ...) is found by
// [d objectForKey:CFSTR("message")], because both are the address of the one
// constant. Here the C bridge keeps the guest's word as it was given (see
// keyOf and member in cg_bridge.mm) and a send's object argument becomes the
// host object the word names -- so the send looked the dictionary up by a
// host address it had never been given, and answered nil. A guest can build
// a notification's userInfo that way in C and read it in an observer by a
// send; the observer never learned which message it had, and the guest sat on
// its loading screen.
//
// So the word is asked for first, as the C side would ask. Where the
// container has it, the answer is the C side's answer: a member or a value
// as the word it went in as. Where it has not, this declines and the send
// goes on through the marshalling as before -- because the other half of the
// guests fill such a container through sends alone, -addObject: of a record's
// address and -objectAtIndex: to read it back, and what a send put in is the
// host address the marshalling made of the word. A container can hold both
// kinds and each is told from the other by its size: a guest's word is below
// 4 GiB and no host address is.
//
// What the sends that change one do is the same, by the word: a set or a
// removal of a key the C side put in changes that entry, where the
// marshalling would have added a second beside it under the host address.
//
// A container with callbacks of the guest's own runs them itself, whichever
// way it is asked (container_callbacks.mm), and takes a host address for the
// word it stands for. There what is not found by the word is not there, and
// is not asked for again; and what a send puts in goes the framework's way,
// which copies a dictionary's key first.
//
// -allKeys, -allValues and -allObjects are answered here outright, since
// Foundation makes an NSArray of what it finds and retains each word as an
// object. The answer is an array of the same kind as the container: no
// callbacks, the guest's words, and known to this side as that.
//
// And a copy made by a send is the kind of container its source was, as
// one made by CFDictionaryCreateCopy is: CoreFoundation copies the null
// callbacks with it, and nothing else would say so afterwards.
bool ObjCBridge::plainContainerSend(const void* receiver, const char* name, uint32_t a,
                                    uint32_t b, uint32_t* answer) {
    uint8_t sides = 0;
    {
        std::lock_guard<std::mutex> held(plain_pointer_containers_mutex_);
        auto it = plain_pointer_containers_.find(receiver);
        if (it != plain_pointer_containers_.end()) sides = it->second;
    }
    if (!sides) return false;
    const bool plain_keys = sides & kPlainKeys, plain_values = sides & kPlainValues;
    const bool called = sides & kGuestCalled;
    auto is = [&](const char* s) { return strcmp(name, s) == 0; };
    auto raw = [](uint32_t w) { return reinterpret_cast<const void*>(uintptr_t(w)); };
    auto isWord = [](const void* v) { return reinterpret_cast<uintptr_t>(v) <= 0xFFFFFFFFu; };
    // What the guest reads for something a plain side holds: its own word,
    // or the handle of what a send put there.
    auto wordOf = [&](const void* v) -> uint32_t {
        if (isWord(v)) return static_cast<uint32_t>(reinterpret_cast<uintptr_t>(v));
        return handleFor(const_cast<void*>(v));
    };
    // An array of the guest's words, as one made with null callbacks is.
    auto wordsArray = [&](const std::vector<const void*>& from) -> uint32_t {
        CFMutableArrayRef made = CFArrayCreateMutable(nullptr, 0, nullptr);
        for (const void* v : from) CFArrayAppendValue(made, raw(wordOf(v)));
        noteHoldsPlainPointers(made);
        return handleFor((void*)CFAutorelease(made));
    };
    auto anyWord = [&](const std::vector<const void*>& from) {
        for (const void* v : from) if (isWord(v)) return true;
        return false;
    };

    CFTypeRef cf = (CFTypeRef)receiver;
    const CFTypeID type = CFGetTypeID(cf);
    if (is("copy") || is("mutableCopy") || is("copyWithZone:") || is("mutableCopyWithZone:")) {
        if (type != CFDictionaryGetTypeID() && type != CFArrayGetTypeID() &&
            type != CFSetGetTypeID()) {
            return false;
        }
        const bool is_mutable = name[0] == 'm';
        id made = is_mutable ? [(id)receiver mutableCopy] : [(id)receiver copy];
        if (!made) return false;
        // The same object, retained, is what an immutable one answers a copy
        // with, and it is noted already.
        if ((const void*)made != receiver)
            noteHoldsPlainPointers((const void*)made, plain_keys, plain_values, called);
        *answer = handleFor((void*)made);
        return true;
    }

    if (type == CFDictionaryGetTypeID()) {
        auto d = (CFMutableDictionaryRef)receiver;
        if (is("allKeys") || is("allValues")) {
            const bool keys = is("allKeys");
            if (keys ? !plain_keys : !plain_values) return false;
            std::vector<const void*> found(static_cast<size_t>(CFDictionaryGetCount(d)));
            if (found.empty()) return false;
            CFDictionaryGetKeysAndValues(d, keys ? found.data() : nullptr,
                                         keys ? nullptr : found.data());
            if (!anyWord(found)) return false;
            *answer = wordsArray(found);
            return true;
        }
        // The rest ask by a key, and only a key held as a word is asked for
        // by the word. Nil is no key to a send, whatever it is to the C side.
        if (!plain_keys) return false;
        const bool sets = is("setObject:forKey:") || is("setObject:forKeyedSubscript:") ||
                          is("setValue:forKey:");
        if (!(sets ? b : a)) return false;
        if (is("objectForKey:") || is("objectForKeyedSubscript:") || is("valueForKey:")) {
            const void* v = nullptr;
            if (!CFDictionaryGetValueIfPresent(d, raw(a), &v)) {
                *answer = 0;
                return called;
            }
            *answer = plain_values ? wordOf(v) : v ? handleFor(const_cast<void*>(v)) : 0;
            return true;
        }
        if (is("removeObjectForKey:")) {
            if (!called && !CFDictionaryContainsKey(d, raw(a))) return false;
            CFDictionaryRemoveValue(d, raw(a));
            *answer = 0;
            return true;
        }
        if (sets) {
            if (called || !CFDictionaryContainsKey(d, raw(b))) return false;
            if (plain_values) {
                CFDictionarySetValue(d, raw(b), raw(a));
            } else {
                // Objects under plain keys: the value is the object the word
                // names, and one that names none is left to the marshalling
                // to say so.
                void* value = isGuestBlockLiteral(a) ? blockFor(a, nullptr) : objectFor(a);
                if (!value || !messageable((const void*)value)) return false;
                CFDictionarySetValue(d, raw(b), value);
            }
            *answer = 0;
            return true;
        }
        return false;
    }

    if (!plain_values) return false;
    const bool by_member = is("containsObject:") || is("indexOfObject:") ||
                           is("indexOfObjectIdenticalTo:") || is("removeObject:") ||
                           is("removeObjectIdenticalTo:") || is("member:");
    if (type == CFArrayGetTypeID()) {
        auto array = (CFMutableArrayRef)receiver;
        const CFIndex n = CFArrayGetCount(array);
        if (is("objectAtIndex:") || is("objectAtIndexedSubscript:") || is("firstObject") ||
            is("lastObject")) {
            const bool indexed = name[0] == 'o';
            // Past the end is the framework's to raise over, or to answer nil.
            if (n == 0 || (indexed && a >= static_cast<uint64_t>(n))) return false;
            const CFIndex at = indexed ? static_cast<CFIndex>(a) : name[0] == 'f' ? 0 : n - 1;
            *answer = wordOf(CFArrayGetValueAtIndex(array, at));
            return true;
        }
        // The sends that look for a member. Foundation's own search of an
        // array is not CoreFoundation's: it reads each member as an object
        // whatever the callbacks were, and a member that is the guest's word
        // is an address this process has nothing at -- a search that did not
        // find its member at once ended the launcher on the next one. So an
        // array that holds any such word is searched here, by the word and by
        // what a send would have made of it, and answered whether the member
        // is found or not. One filled by sends alone is left to Foundation as
        // it always was. Nil is no member to a send, though such an array
        // may hold nulls: it is found nowhere and removes nothing.
        if (!by_member) return false;
        std::vector<const void*> members(static_cast<size_t>(n));
        if (n) CFArrayGetValues(array, CFRangeMake(0, n), members.data());
        if (!anyWord(members)) return false;
        const void* sent = a ? objectFor(a) : nullptr;
        // The object sent is asked whether it is equal to each member in
        // turn, as Foundation asks it, where both are objects.
        const bool asks = !is("indexOfObjectIdenticalTo:") && !is("removeObjectIdenticalTo:") &&
                          sent && messageable(sent);
        auto isMember = [&](const void* v) {
            if (!a) return false;
            if (v == raw(a) || (sent && v == sent)) return true;
            if (!asks || !v) return false;
            const void* held = isWord(v) ? containerObject(wordOf(v)) : v;
            if (!held) return false;
            HostCall out(*this);
            return held == sent || [(id)sent isEqual:(id)held];
        };
        if (is("containsObject:") || is("indexOfObject:") || is("indexOfObjectIdenticalTo:")) {
            CFIndex at = 0;
            while (at < n && !isMember(members[static_cast<size_t>(at)])) ++at;
            // NSNotFound, as a 32-bit guest reads it.
            if (is("containsObject:")) *answer = at < n ? 1u : 0u;
            else *answer = at < n ? static_cast<uint32_t>(at) : 0x7FFFFFFFu;
            return true;
        }
        if (is("removeObject:") || is("removeObjectIdenticalTo:")) {
            for (CFIndex i = n - 1; i >= 0; --i) {
                if (i >= CFArrayGetCount(array) || !isMember(CFArrayGetValueAtIndex(array, i)))
                    continue;
                CFArrayRemoveValueAtIndex(array, i);
            }
            *answer = 0;
            return true;
        }
        return false;
    }
    if (type == CFSetGetTypeID()) {
        auto set = (CFMutableSetRef)receiver;
        // A set's own search is CoreFoundation's and compares the words, so
        // what is not found by the guest's word goes on to be looked for as
        // a send would have put it. Nil is no member here either.
        if (by_member && !a) return false;
        if (is("member:") || is("containsObject:")) {
            const void* held = nullptr;
            if (!CFSetGetValueIfPresent(set, raw(a), &held)) {
                *answer = 0;
                return called;
            }
            *answer = is("member:") ? wordOf(held) : 1u;
            return true;
        }
        if (is("removeObject:")) {
            // And then the marshalling's turn, for one a send put in.
            CFSetRemoveValue(set, raw(a));
            *answer = 0;
            return called;
        }
        if (is("allObjects")) {
            std::vector<const void*> found(static_cast<size_t>(CFSetGetCount(set)));
            if (found.empty()) return false;
            CFSetGetValues(set, found.data());
            if (!anyWord(found)) return false;
            *answer = wordsArray(found);
            return true;
        }
    }
    return false;
}

void ObjCBridge::forgetPlainPointers(const void* container) {
    std::lock_guard<std::mutex> held(plain_pointer_containers_mutex_);
    plain_pointer_containers_.erase(container);
}

bool ObjCBridge::callsGuestContainerCallbacks(const void* container) const {
    if (!container || !anyPlainContainers()) return false;
    std::lock_guard<std::mutex> held(plain_pointer_containers_mutex_);
    auto it = plain_pointer_containers_.find(container);
    return it != plain_pointer_containers_.end() && (it->second & kGuestCalled);
}

bool ObjCBridge::holdsPlainPointers(const void* container) const {
    if (!container) return false;
    std::lock_guard<std::mutex> held(plain_pointer_containers_mutex_);
    auto it = plain_pointer_containers_.find(container);
    return it != plain_pointer_containers_.end() && (it->second & kPlainValues);
}

bool ObjCBridge::holdsPlainKeys(const void* container) const {
    if (!container) return false;
    std::lock_guard<std::mutex> held(plain_pointer_containers_mutex_);
    auto it = plain_pointer_containers_.find(container);
    return it != plain_pointer_containers_.end() && (it->second & kPlainKeys);
}

// Whether the object at a word is no longer the one its stand-in was made for.
// Swift frees an object into the guest's own heap, which says nothing here, and
// the next block of that size is the same one: a dictionary literal's array of
// pairs is freed as the dictionary takes its place, and the framework given the
// dictionary sent -objectForKey: to an array. Told by the class_t in the first
// word, which nothing changes while an object lives: KVO and object_setClass
// re-label the stand-in.
bool ObjCBridge::standInIsForAnother(uint32_t word, const void* proxy) const {
    auto made = swift_proxy_isa_.find(proxy);
    return made != swift_proxy_isa_.end() && memory_.isMapped(word) &&
           memory_.read<uint32_t>(word) != made->second;
}

// Kept, and its object's word with it: a framework may still name it, and the
// next object of its class at the address is stood for by the same one, so that
// a list built over and over costs no more stand-ins than it has places.
void ObjCBridge::putStandInAway(uint32_t word) {
    auto it = swift_proxies_.find(word);
    if (it == swift_proxies_.end()) return;
    earlier_swift_proxies_[word].push_back(it->second);
    swift_proxies_.erase(it);
}

void* ObjCBridge::swiftProxyFor(uint32_t guest_obj, void* cls) {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto it = swift_proxies_.find(guest_obj);
    if (it != swift_proxies_.end()) {
        if (!standInIsForAnother(guest_obj, it->second)) return it->second;
        putStandInAway(guest_obj);
    }
    if (auto before = earlier_swift_proxies_.find(guest_obj); before != earlier_swift_proxies_.end()) {
        for (void*& one : before->second) {
            if (standInIsForAnother(guest_obj, one)) continue;
            void* const again = one;
            one = before->second.back();
            before->second.pop_back();
            swift_proxies_.emplace(guest_obj, again);
            return again;
        }
    }
    id proxy = class_createInstance((Class)cls, 0);
    if (!proxy) return nullptr;
    if (swiftMetadataFor(cls) && memory_.isMapped(guest_obj)) {
        swift_proxy_isa_.emplace((const void*)proxy, memory_.read<uint32_t>(guest_obj));
    }
    // The map owns the create's reference and never forgets it. Deliberately
    // no [proxy retain] on top: a retain is a send, the guest may have a
    // retain of its own on this class, and a send from under handles_mutex_
    // re-enters swiftObjectOf and deadlocks on it. What actually protects a
    // stand-in whose count comes up short is guestDealloc declining to run
    // for one; see there.
    swift_proxies_.emplace(guest_obj, (void*)proxy);
    swift_proxy_of_.emplace((const void*)proxy, guest_obj);
    any_swift_proxy_.store(true, std::memory_order_release);
    return (void*)proxy;
}

void* ObjCBridge::standInThereIsFor(uint32_t word) const {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto it = swift_proxies_.find(word);
    return it == swift_proxies_.end() || standInIsForAnother(word, it->second) ? nullptr : it->second;
}

uint32_t ObjCBridge::swiftObjectOf(const void* proxy) const {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto it = swift_proxy_of_.find(proxy);
    return it == swift_proxy_of_.end() ? 0 : it->second;
}

// IOS32_FIXED_LAYOUT_COUNTED=0: the stand-in of an instance laid out the
// guest's way is made and kept as a Swift object's is, as before. See
// standInForFixedLayout.
static bool fixedLayoutCounted() {
    static const bool counted = [] {
        const char* v = getenv("IOS32_FIXED_LAYOUT_COUNTED");
        return !(v && *v == '0');
    }();
    return counted;
}

// The stand-in the host is given for an instance of a class laid out the
// guest's way (see guestIvarsAtFixedOffsets and guestAllocWithZone), counted
// as the object's own count.
//
// It was made as a Swift object's is: on the host's heap, with the map's
// reference its only one, kept when its count reached zero, and with the
// guest's objc_retain and objc_release doing nothing to it, because these
// calls skipped a word whose first bytes are no host class. An instance like
// that is no Swift object, and none that counts itself; see swift_counts.mm.
// Its count is the runtime's, as every Objective-C object's is: the
// +alloc that made it is the guest's reference, its retains and releases are
// the guest's, and its -dealloc runs when the last of them, or a framework's,
// goes. None of that happened for an app built with ARC, so nothing one built
// with Xcode 11 or later made of its own NSObject subclasses was ever freed,
// and no -dealloc of theirs ever ran: measured with one binary on a 32-bit
// iPhone and here, a delegate let go of, an object observing itself, a
// connection's delegate, all died at their last release on the phone and
// never here. An MRC app's last -release did reach the stand-in -- the ledger
// had written the +alloc down as the guest's -- and ran the guest's -dealloc,
// whose [super dealloc] went on to NSObject's, the stand-in being outside the
// window, and freed it while both maps still named it.
//
// So the map's reference is the guest's +alloc, and the stand-in is counted
// as an instance of the guest's own: ledgered answers no for its word, so a
// -retain, -release or -autorelease, objc_retain, objc_release,
// objc_autorelease, objc_storeStrong and the rest reach its count and nothing
// is declined; and the release that takes the count to nothing is its
// -dealloc, the guest's chain and then recycleInstance, which gives back the
// guest's block with the stand-in's (see there). And it is made in the guest
// window rather than on the host's heap, as an ordinary instance is, so that
// once it is gone it is a corpse in a block that waits before it is reissued
// (recycleInstance) and not freed memory: a framework that names a delegate
// unretained, as the era's did, then hands back an object whose class
// answers rather than a pointer into whatever malloc put there next. Noted
// as a guest instance, so the session's end takes what is still alive of
// them apart as it does the rest (tearDownGuestInstances).
void* ObjCBridge::standInForFixedLayout(uint32_t guest_obj, void* cls) {
    if (!fixedLayoutCounted()) return swiftProxyFor(guest_obj, cls);
    const size_t size = class_getInstanceSize((Class)cls);
    const uint32_t at = size ? allocGuest(size) : 0;
    if (!at) return nullptr;
    void* block = memory_.host(at);
    memset(block, 0, size);
    // Named before it is made, so that anything the construction asks of the
    // guest -- a C++ constructor the runtime knows of -- is asked of the
    // guest's block.
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto was = swift_proxies_.find(guest_obj);
        if (was != swift_proxies_.end()) {
            // A box made for the address before it was this instance's. Not
            // possible for a block just handed out, which no word named yet;
            // said, and forgotten, if it is ever seen.
            static uint32_t said = 0;
            if (++said <= 5) {
                NSLog(@"ios32: the stand-in map already had %#x, a new instance's; it is "
                      @"this instance's now",
                      guest_obj);
            }
            swift_proxy_of_.erase(was->second);
            swift_proxy_isa_.erase(was->second);
            counted_stand_ins_.erase(was->second);
            swift_proxies_.erase(was);
        }
        // Assigned, not emplaced: an entry left for the block's address by
        // something that went without being forgotten must not go on
        // answering for it -- under the switch, a stand-in freed by
        // NSObject's -dealloc left its reverse entry, and the next one malloc
        // put at that address was answered with the dead instance's word.
        swift_proxies_[guest_obj] = block;
        swift_proxy_of_[(const void*)block] = guest_obj;
        counted_stand_ins_.insert((const void*)block);
        any_swift_proxy_.store(true, std::memory_order_release);
        any_counted_stand_in_.store(true, std::memory_order_release);
    }
    id proxy = objc_constructInstance((Class)cls, block);
    noteGuestInstance(block);
    return (void*)proxy;
}

bool ObjCBridge::countsStandIn(const void* proxy) const {
    if (!proxy || !any_counted_stand_in_.load(std::memory_order_acquire)) return false;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    return counted_stand_ins_.count(proxy) != 0;
}

bool ObjCBridge::countsStandInFor(uint32_t word) const {
    if (!word || !any_counted_stand_in_.load(std::memory_order_acquire)) return false;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto p = swift_proxies_.find(word);
    return p != swift_proxies_.end() && counted_stand_ins_.count(p->second) != 0;
}

// A counted stand-in going, out of the maps: the guest block it stood for,
// or 0 for anything else. See recycleInstance.
uint32_t ObjCBridge::forgetCountedStandIn(const void* proxy) {
    if (!proxy || !any_counted_stand_in_.load(std::memory_order_acquire)) return 0;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    if (!counted_stand_ins_.erase(proxy)) return 0;
    auto of = swift_proxy_of_.find(proxy);
    if (of == swift_proxy_of_.end()) return 0;
    const uint32_t word = of->second;
    swift_proxy_of_.erase(of);
    auto p = swift_proxies_.find(word);
    if (p != swift_proxies_.end() && p->second == proxy) swift_proxies_.erase(p);
    return word;
}

// Whether something objectFor answered with may be messaged at all.
//
// An object of the guest's is guest memory with a native isa written into its
// first word -- and so is every other allocation it ever made, which the
// address alone cannot tell apart from an object. The isa is what separates
// them, and a class is the one field whose value gives the answer away: a real
// one is a host pointer, far past the four gigabytes a guest address can
// reach, so anything that would fit in a guest pointer is the guest's own bytes
// read as a class. Messaging those faults inside libobjc, several frames below
// anything that could say whose pointer it was.
//
// The isa word is read and masked here rather than by object_getClass, and the
// class it names is never followed.
//
// Asking the runtime looks like the same thing and is not, on the hardware this
// is meant to protect. An arm64e isa is signed; object_getClass authenticates
// it before it masks anything, and an authentication that fails traps there and
// then rather than handing back a value to be judged. So the guard against a
// fault inside libobjc was itself the fault inside libobjc: a phone log ending
// `fatal signal 5 at object_getClass`, under a guest block that had read its
// captured self out of a frame something else had since been given, and the
// return address 476 bytes into msgSend -- which is this call and no other, the
// only other one being most of the method further on. None of it reproduces in
// the simulator, which has no pointer authentication at all, and that is the
// whole reason it stood this long.
//
// The mask clears the bits the runtime keeps its own state in -- the tag bits
// below the address, the retain count and the flags above it -- and a plain
// pointer comes through it unchanged. Which bits those are is the runtime's to
// say, not this file's: a phone from before the A12 packs its isa differently,
// and the arm64e mask that used to be written in here refused every object on
// an iPad Pro, so that no app started there at all. See isa_class.h. What is
// left is only ever asked whether it could be a host address; it is not
// dereferenced, and a forged word that gets past this still reaches the
// runtime further along. This is the cheap half of the question, and it costs
// a load and a compare -- less than the call it replaces.
// Whether an object's lifetime is UIKit's alone for the length of a touch
// sequence -- a UITouch or the UITouchesEvent that carries it -- so the
// guest's own retain and release of it must do nothing. See the two gates in
// the retain/release paths for why.
//
// Answered by class and cached, because it is asked on the retain/release path
// -- one of the hottest the bridge has -- and isKindOfClass walks a chain. The
// walk happens once per class; every send after is a hash lookup.
bool ObjCBridge::uikitOwnsLifetime(const void* obj) const {
    if (!obj) return false;
    Class c = object_getClass((__bridge id)obj);
    // Walked only from a class that is one. A host object's memory is read
    // whatever has become of it, and a freed one's first word is malloc's
    // encoded free-list link: one such word, 0x6a70c5f12e0010, went to
    // class_getSuperclass from here.
    if (!c || !isRegisteredClass((const void*)c)) return false;
    static std::mutex m;
    static std::unordered_map<const void*, bool> cache;
    std::lock_guard<std::mutex> held(m);
    auto it = cache.find((const void*)c);
    if (it != cache.end()) return it->second;
    static Class touch_class = objc_getClass("UITouch");
    static Class event_class = objc_getClass("UIEvent");
    // Walked, not asked: the object is about to be retained or released for
    // the guest, and -isKindOfClass: is a message -- forwarded by a guest
    // NSProxy, and fatal on an object whose class is there but whose cache is
    // not.
    const bool owned = classDescendsFrom((const void*)c, touch_class) ||
                       classDescendsFrom((const void*)c, event_class);
    cache.emplace((const void*)c, owned);
    return owned;
}

// Where in the bitmap a pointer's bit is: 4096 bits, by a multiplicative hash,
// so that the pointers of one malloc page do not fill one word between them.
static inline uint32_t opaquePlainBit(const void* p) {
    return static_cast<uint32_t>(
        (reinterpret_cast<uintptr_t>(p) * 0x9E3779B97F4A7C15ull) >> 52);
}

// A host pointer an opaque token stands for, which is not an object.
//
// objectFor answers a token with the pointer it was minted for -- it is the one
// resolver the generated bridges have -- and a token is a word like any other:
// a guest that messages an instance it has freed leaves whatever its registers
// held where the arguments go, and one of those words was an audio queue's
// token. messageable() says yes to any host address, hostInitIfRaw was handed
// object_getClass of it, and an AudioQueueRef is not an address at all: the
// launcher ended in object_getClass.
//
// Not "every opaque pointer": a Protocol is minted as one and is an object a
// guest hands to -conformsToProtocol:. So the set is the pointers that were no
// object when they were minted, and one found in it is asked again, the
// careful way, because an address a queue gave up may be an object's by now.
// The bitmap in front is what every other host object pays: one load.
bool ObjCBridge::opaqueThatIsNoObject(const void* obj) const {
    const uint32_t bit = opaquePlainBit(obj);
    if (__builtin_expect(
            !((opaque_plain_bits_[bit >> 6].load(std::memory_order_relaxed) >> (bit & 63)) & 1),
            1)) {
        return false;
    }
    {
        std::lock_guard<std::mutex> held(opaque_plain_mutex_);
        if (!opaque_plain_.count(obj)) return false;
    }
    return !isNativeObject(obj);
}

bool ObjCBridge::messageable(const void* obj) const {
    if (!obj) return false;
    // A head this side made stands for a real object; what it holds is a
    // stand-in class_t, which is not something the runtime would recognise.
    {
        const uint8_t* p = static_cast<const uint8_t*>(obj);
        if (p >= memory_.base() && p < memory_.base() + GuestMemory::kAddressSpace &&
            shell_objects_.count(static_cast<uint32_t>(p - memory_.base()))) {
            return true;
        }
    }
    if (!couldBeAnAddress(obj)) return false;
    const uint8_t* p = static_cast<const uint8_t*>(obj);
    // A host address is taken on trust, with the one exception this side can
    // name without reading it: see opaqueThatIsNoObject.
    if (p < memory_.base() || p >= memory_.base() + GuestMemory::kAddressSpace) {
        return !opaqueThatIsNoObject(obj);
    }
    // The guest's own memory, where a word of the guest's may be a number: the
    // eight bytes there are read only where all of them can be. INT_MAX is the
    // last byte of the stack, and the page after it is closed.
    // The class it names is then asked of the runtime -- see
    // isRegisteredClass, which is the whole of the test.
    uintptr_t isa = 0;
    return readIsa(obj, &isa) && isRegisteredClass(classInIsa(isa));
}

// The stronger question the argument sites ask: not "may this be messaged"
// but "could this be an object at all". A word that fails it is not a
// judgement call about what the guest meant -- passing it on is a fault the
// moment the callee retains it, and nil is what an argument the guest never
// filled in looks like.
bool ObjCBridge::cannotBeAnObject(const void* obj) const {
    if (!obj) return false;  // nil is a perfectly good argument
    if (!couldBeAnAddress(obj)) return true;
    const uint8_t* p = static_cast<const uint8_t*>(obj);
    // Only inside the guest window, where the bytes are the guest's and the
    // isa is readable without a fault. A host address is left alone: this
    // bridge did not invent it and reading it is the thing being avoided --
    // but for the pointer behind an opaque token, which this side minted and
    // knows was no object.
    if (p < memory_.base() || p >= memory_.base() + GuestMemory::kAddressSpace) {
        return opaqueThatIsNoObject(obj);
    }
    return !messageable(obj);
}

// One address per selector name across every loaded image, which is what
// libobjc does and what guest code written against libobjc assumes.
//
// A guest SEL is the address of its own name -- see guestSelector -- and the
// same selector reaches the guest by two routes: out of its own image's
// __objc_methname, and minted here when the bridge hands one back. Two
// addresses holding the same characters. sel_isEqual was taught to compare the
// names because of that, but a guest that compares the pointers itself cannot
// be taught anything: Logos' substrate-free generator walks
// class_copyMethodList and takes the entry whose method_getName *equals*
// @selector(createMusicDataArray), and no entry ever did. It found nothing,
// installed nothing, and said nothing -- a tweak whose initialisers ran and
// whose hooks were not there.
//
// dyld rewrites the selrefs of every image it loads for exactly this reason.
// So does this, at bind time, before a line of guest code runs.
int ObjCBridge::uniqueSelectors(const Image& img, uint32_t slide) {
    const ImageSection* sec = img.findSection("__DATA", "__objc_selrefs");
    if (!sec) return 0;
    int aimed = 0;
    for (uint32_t off = 0; off + 4 <= sec->size; off += 4) {
        const uint32_t at = sec->addr + slide + off;
        if (!memory_.isMapped(at)) continue;
        const uint32_t p = memory_.read<uint32_t>(at);
        if (!p || !memory_.isMapped(p)) continue;
        const std::string name = guestString(p);
        if (name.empty()) continue;
        auto [it, added] = guest_selectors_.emplace(name, p);
        if (added || it->second == p) continue;
        // A name this side had already minted a copy of, or that an earlier
        // image owns. The cell is writable -- it is __DATA -- and after this
        // the guest's own @selector() and everything the bridge hands back are
        // the same pointer.
        if (!memory_.isWritable(at)) continue;
        memory_.write<uint32_t>(at, it->second);
        ++aimed;
    }
    return aimed;
}

// The guest's own frame rate. Atomic because the presenter reads it on
// whichever thread ended the frame and the guest sets it on its own.
std::atomic<int> g_guest_fps{0};
int ios32GuestFrameRate() { return g_guest_fps.load(std::memory_order_relaxed); }
void ios32SetGuestFrameRate(int fps) {
    g_guest_fps.store(fps > 0 && fps <= 240 ? fps : 0, std::memory_order_relaxed);
}

bool ObjCBridge::claimDisplayTick(const char* sel, bool* claimed) {
    *claimed = false;
    // On the main thread only, which is the only place a display link fires.
    // in_display_tick_ is a plain bool and is allowed to be, because this is
    // the one thread that ever touches it.
    if (!sel || !NSThread.isMainThread) return true;
    const char* want = display_sel_.load(std::memory_order_relaxed);
    if (!want || strcmp(sel, want) != 0) return true;
    // That one arrived at all, once per session. "The guest's frame callback
    // never ran" and "it ran and was dropped" are different faults and look
    // identical from outside.
    if (!display_tick_seen_) {
        display_tick_seen_ = true;
        NSLog(@"ios32: the guest's -%s is arriving", sel);
    }
    // Nor one into a turn of the loop taken for a transition: see
    // finishTransition.
    if (in_transition_turn_) return false;
    if (in_display_tick_) {
        // Dropped, which is what the hardware does: a display link that cannot
        // be serviced in time skips the tick rather than stacking it. Said
        // once a session, because a guest in this state is in it every frame.
        if (!display_skip_said_) {
            display_skip_said_ = true;
            NSLog(@"ios32: -%s arrived while the last frame was still running; "
                  @"skipped, the way a display link skips one it cannot serve",
                  sel);
        }
        return false;
    }
    in_display_tick_ = true;
    *claimed = true;
    return true;
}

void ObjCBridge::releaseDisplayTick() { in_display_tick_ = false; }

void ObjCBridge::forgetDisplayTick() {
    display_sel_.store(nullptr, std::memory_order_relaxed);
    in_display_tick_ = false;
}

// A constant string of the guest's, as this side holds it: the record the
// compiler lays out for @"..." in an image of its own -- the class every
// constant string has, the flags that say 8-bit or UTF-16, the characters and
// how many -- made at run time. clang emits exactly these four fields into
// __DATA,__cfstring for this host (0x7c8 over ASCII with its NUL, 0x7d0 over
// UTF-16, the word after the flags zero), and CoreFoundation reads them and
// never asks where they lie.
//
// Not -[NSString initWithBytes:length:encoding:], which is what this was: a
// short ASCII string made that way is a tagged pointer, a value that is the
// same for every string with those characters whoever made it. The constant's
// guest address was registered against that value, so a string the frameworks
// built later with the same text -- a substring cut out of a file -- reached
// the guest as the constant's own address. On a device the two are different
// objects, and a guest that compares a parsed name against its constants with
// == takes the branch a device never takes. A record is an object of its own:
// nothing else is at its address, -copy and +stringWithString: answer it
// itself, and -retain and -release are nothing, which is a device's constant.
//
// Kept for the process and never freed: a framework handed one may keep it
// for good, as it may a constant of an image that is never unloaded. One per
// address and contents, so that launching an app again makes none.
// IOS32_LITERAL_RECORDS=0 makes them the old way.
namespace {
struct HostConstantString {
    void* isa;
    uint32_t flags;
    uint32_t zero;
    const void* chars;
    long length;
};

void* hostConstantString(uint32_t addr, const void* chars, uint32_t length, bool wide) {
    static std::mutex lock;
    static std::unordered_map<std::string, void*> made;
    // The isa a compiled literal carries, which is the record
    // __CFConstantStringClassReference names: read out of a CFSTR of this
    // side's own rather than looked up by that name (runtime_classes.h).
    static void* const isa = ios32::constantStringIsa();
    if (!isa) return nullptr;
    const size_t bytes = static_cast<size_t>(length) * (wide ? 2 : 1);
    std::string key(reinterpret_cast<const char*>(&addr), 4);
    key.push_back(wide ? 'w' : 'n');
    key.append(static_cast<const char*>(chars), bytes);
    std::lock_guard<std::mutex> held(lock);
    auto had = made.find(key);
    if (had != made.end()) return had->second;
    auto* record = static_cast<HostConstantString*>(calloc(1, sizeof(HostConstantString)));
    // With a terminator of the unit's width after them, which the 8-bit
    // flags promise and the UTF-16 ones do not mind.
    void* copy = calloc(bytes + 2, 1);
    if (!record || !copy) {
        free(record);
        free(copy);
        return nullptr;
    }
    memcpy(copy, chars, bytes);
    record->isa = isa;
    record->flags = wide ? 0x7d0u : 0x7c8u;
    record->chars = copy;
    record->length = static_cast<long>(length);
    made.emplace(std::move(key), record);
    return record;
}
}  // namespace

bool ObjCBridge::literalRecordsWanted() {
    static const bool wanted = [] {
        const char* v = getenv("IOS32_LITERAL_RECORDS");
        return !(v && v[0] == '0' && !v[1]);
    }();
    return wanted;
}

int ObjCBridge::bindConstantStrings(const Image& img, uint32_t slide) {
    const ImageSection* sec = img.findSection("__DATA", "__cfstring");
    if (!sec) return 0;
    // struct __builtin_CFString { isa; flags; const char *str; long length; }
    // flags 0x7c8 marks 8-bit contents, 0x7d0 UTF-16.
    for (uint32_t off = 0; off + 16 <= sec->size; off += 16)
        bindConstantString(sec->addr + slide + off);
    return static_cast<int>(constant_strings_);
}

bool ObjCBridge::bindConstantString(uint32_t addr) {
    {
        uint32_t flags = memory_.read<uint32_t>(addr + 4);
        uint32_t data = memory_.read<uint32_t>(addr + 8);
        uint32_t len = memory_.read<uint32_t>(addr + 12);
        if (!data || !memory_.isMapped(data)) return false;
        // The length comes out of guest-writable memory, and a bogus one would
        // make Foundation copy that many bytes from the guest window -- running
        // off the end of it for anything large enough.
        uint64_t span = static_cast<uint64_t>(len) * ((flags & 0x10) ? 2 : 1);
        if (len > (1u << 20) ||
            static_cast<uint64_t>(data) + span > GuestMemory::kAddressSpace) {
            return false;
        }
        // A path into the device's media directory, which is this guest's
        // own here: the constant is made with that directory in its place.
        //
        // This is the one place a guest's constant becomes a host string,
        // and a path the guest builds on one goes to the file manager, which
        // is the host's and asks nobody. An app of iPhone OS 2 keeps its
        // library under @"/var/mobile/Media/DCIM/": it makes the directory,
        // copies its samples in and lists them, all through NSFileManager,
        // and with no such directory on any host the list was empty and the
        // first -objectAtIndex: of it raised. The string the guest reads
        // back is the moved one, as NSHomeDirectory()'s is its home's. See
        // guestDeviceMediaPath for what is moved and what is not.
        NSString* moved = nil;
        {
            const bool wide = flags & 0x10;
            auto unit = [&](uint32_t i) -> unsigned {
                return wide ? memory_.read<uint16_t>(data + i * 2) : memory_.read<uint8_t>(data + i);
            };
            if (len >= 17 && len <= 1024 && unit(0) == '/' && (unit(1) == 'v' || unit(1) == 'p')) {
                NSString* text =
                    [[NSString alloc] initWithBytes:memory_.host(data)
                                             length:static_cast<NSUInteger>(span)
                                           encoding:wide ? NSUTF16LittleEndianStringEncoding
                                                         : NSUTF8StringEncoding];
                std::string to;
                if (text.UTF8String && guestDeviceMediaPath(text.UTF8String, &to))
                    moved = [[NSString alloc] initWithUTF8String:to.c_str()];
                [text release];
            }
        }
        NSString* str = nil;
        if (moved && literalRecordsWanted()) {
            std::vector<unichar> units(moved.length + 1);
            [moved getCharacters:units.data() range:NSMakeRange(0, moved.length)];
            str = (NSString*)hostConstantString(addr, units.data(),
                                                static_cast<uint32_t>(moved.length), true);
            [moved release];
        } else if (moved) {
            str = moved;
        } else if (literalRecordsWanted()) {
            // A record; see hostConstantString. 8-bit contents are ASCII in
            // every image a compiler of this century wrote, and those go as
            // they are. Bytes past ASCII under the 8-bit flag are read as
            // UTF-8, as they always were here, and held as UTF-16: the 8-bit
            // form means the system's encoding to CoreFoundation, which is
            // not UTF-8.
            const uint8_t* chars = memory_.host(data);
            if (flags & 0x10) {
                str = (NSString*)hostConstantString(addr, chars, len, true);
            } else if (std::all_of(chars, chars + len, [](uint8_t c) { return c < 0x80; })) {
                str = (NSString*)hostConstantString(addr, chars, len, false);
            } else {
                NSString* read = [[NSString alloc] initWithBytes:chars
                                                          length:len
                                                        encoding:NSUTF8StringEncoding];
                if (!read) return false;
                std::vector<unichar> units(read.length + 1);
                [read getCharacters:units.data() range:NSMakeRange(0, read.length)];
                str = (NSString*)hostConstantString(addr, units.data(),
                                                    static_cast<uint32_t>(read.length), true);
                [read release];
            }
        } else if (flags & 0x10) {
            str = [[NSString alloc] initWithBytes:memory_.host(data)
                                           length:len * 2
                                         encoding:NSUTF16LittleEndianStringEncoding];
        } else {
            str = [[NSString alloc] initWithBytes:memory_.host(data)
                                           length:len
                                         encoding:NSUTF8StringEncoding];
        }
        if (!str) return false;
        image_objects_.emplace(addr, (void*)str);
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            handles_.emplace((void*)str, addr);  // so handleFor round-trips
        }
        ++constant_strings_;
    }
    return true;
}

uint64_t ObjCBridge::guestAllocations() const { return g_guest_allocs; }

const Image* ObjCBridge::libraryHolding(uint32_t addr) const {
    const auto& images = loader_.images();
    for (size_t k = 1; k < images.size(); ++k) {
        const auto& [img, slide] = images[k];
        const ImageSegment* seg = img->segments();
        for (uint32_t i = 0; i < img->segmentCount(); ++i) {
            const uint64_t lo = uint64_t(seg[i].vmaddr) + slide;
            if (seg[i].vmsize && addr >= lo && addr < lo + seg[i].vmsize) return img;
        }
    }
    return nullptr;
}

bool ObjCBridge::isSwiftRuntimeClass(const void* cls) const {
    // A generic instance -- _SwiftStringStorage<UInt8> -- is made at run time
    // on the guest's heap, so it is the first ancestor the runtime's image
    // holds that answers.
    for (Class c = (Class)cls; c && isSynthesisedClass((const void*)c); c = class_getSuperclass(c)) {
        auto own = synthesised_guest_.find((const void*)c);
        if (own == synthesised_guest_.end() || own->second < kLibraryBase) continue;
        if (const Image* lib = libraryHolding(own->second))
            if (lib->installName().compare(0, 8, "libswift") == 0) return true;
    }
    return false;
}

// The bundle of the embedded framework whose image holds a guest address,
// or null for the app's own image and for anything that is not in an image a
// framework brought. Made once per framework: the answer is a bundle the guest
// will go on asking for, and two of them for one directory would compare
// unequal.
void* ObjCBridge::frameworkBundleHolding(uint32_t addr) {
    if (const Image* img = libraryHolding(addr)) {
        // The image keeps only the last component of its install name -- the
        // converter writes "SVProgressHUD" for
        // "@rpath/SVProgressHUD.framework/SVProgressHUD" -- so the directory is
        // that name with .framework after it. Looking for ".framework/" in it
        // found nothing, and every framework's class was given the app's
        // bundle, where a framework that ships a .bundle of images of its own
        // then looks for it. A plain dylib among the app's Frameworks has no
        // such directory.
        const std::string name(img->installName());
        if (name.empty() || guest_bundle_path_.empty()) return nullptr;
        const std::string dir = name + ".framework";
        auto known = framework_bundles_.find(dir);
        if (known != framework_bundles_.end()) return known->second;
        NSString* path = [NSString stringWithFormat:@"%s/Frameworks/%s",
                                                    guest_bundle_path_.c_str(), dir.c_str()];
        BOOL is_dir = NO;
        NSBundle* b = [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&is_dir] && is_dir
                          ? [[NSBundle alloc] initWithPath:path]
                          : nil;
        framework_bundles_[dir] = (void*)b;  // kept for the session, like guest_bundle_
        return (void*)b;
    }
    return nullptr;
}

bool ObjCBridge::bundleIsLoadedHere(const void* bundle) const {
    if (!bundle || !guest_bundle_) return false;
    if (bundle == guest_bundle_) return true;
    if (![(id)bundle isKindOfClass:[NSBundle class]]) return false;
    // By the directory's name, as frameworkBundleHolding has it.
    NSString* dir = [(NSBundle*)bundle bundlePath];
    if (![dir.pathExtension isEqualToString:@"framework"] ||
        ![dir.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:@"Frameworks"])
        return false;
    const std::string name = dir.lastPathComponent.stringByDeletingPathExtension.UTF8String;
    const auto& images = loader_.images();
    for (size_t k = 1; k < images.size(); ++k)
        if (name == images[k].first->installName()) return true;
    return false;
}

// How long a string a method declaring a `char*` return may hand back: any
// the guest could hold, short of a pointer that runs on with no zero at all.
static constexpr size_t kLongestReturnedCString = size_t(256) << 20;

uint32_t ObjCBridge::guestCString(const char* s, size_t limit) {
    // A copy of a native string placed where guest code can read it. Cached so
    // repeated calls hand back the same address instead of leaking one per use.
    // The length cap is a guard against being handed something that is not a
    // string at all: strnlen stops rather than running until it finds a zero.
    if (!s || strnlen(s, limit) >= limit) return 0;
    size_t n = strlen(s) + 1;
    // The copy handed out before is the guest's to write in, as every buffer
    // -UTF8String answers is on a phone, where each call has its own: a copy
    // that no longer says what it was made to say is left to whoever holds it
    // and a new one is made.
    auto it = guest_cstrings_.find(s);
    if (it != guest_cstrings_.end()) {
        const uint32_t at = it->second;
        if (at && memory_.isMapped(at) && memory_.regionEnd(at) >= static_cast<uint64_t>(at) + n &&
            memcmp(memory_.host(at), s, n) == 0)
            return at;
        static int told = 0;
        if (at && told < 8) {
            ++told;
            NSLog(@"ios32: the copy of \"%.40s\" handed out at %#x was written over; a new one is made",
                  s, at);
        }
        guest_cstrings_.erase(it);
    }
    // And room after the zero, zeroed, as CF's own buffer had: -UTF8String
    // wrote into one sized for the longest UTF-8 the string could be, three
    // bytes a character, and what the zero left of it was zeros. A guest can
    // build its AES key by copying 32 bytes from -UTF8String of a 15-letter
    // passphrase, the zero and the 16 after it included. A copy that ends at
    // its zero fills its 16-byte block exactly, so the key's second half is
    // whatever the next block holds -- zeros the first time, and the next
    // allocation's bytes by the time the cached copy is handed back, when what
    // the key decrypts is noise.
    const size_t room = n + std::min<size_t>(2 * (n - 1), 256);
    uint32_t addr = allocGuest(room);
    if (addr) {
        memcpy(memory_.host(addr), s, n);
        memset(memory_.host(addr + static_cast<uint32_t>(n)), 0, room - n);
    }
    guest_cstrings_.emplace(s, addr);
    return addr;
}

// How many bytes a character of the C string a send answered takes: 1, or 2 or
// 4 where the method is -cStringUsingEncoding: and the encoding it was asked
// for is one of sixteen or thirty-two bits.
//
// -cStringUsingEncoding: is declared `const char*` whatever the encoding, and
// a string in NSUnicodeStringEncoding is a run of 16-bit units ended by a
// 16-bit zero: "mesh" is 6d 00 65 00 73 00 ..., whose second byte is
// zero. Copied as a C string, the guest was handed "m". A guest can turn every
// name in its scene file into a wide string this way and hash the units;
// every hash was then the hash of one letter, no object was found under any of
// them, and its first draw went through the null it had for a mesh.
//
// The encoding is the method's first argument, as the host was given it.
static size_t returnedCStringUnit(const char* sel_name, uint64_t encoding) {
    if (!sel_name || strcmp(sel_name, "cStringUsingEncoding:") != 0) return 1;
    switch (static_cast<uint32_t>(encoding)) {
    case 10:           // NSUnicodeStringEncoding, which is NSUTF16StringEncoding
    case 0x90000100u:  // NSUTF16BigEndianStringEncoding
    case 0x94000100u:  // NSUTF16LittleEndianStringEncoding
        return 2;
    case 0x8c000100u:  // NSUTF32StringEncoding
    case 0x98000100u:  // NSUTF32BigEndianStringEncoding
    case 0x9c000100u:  // NSUTF32LittleEndianStringEncoding
        return 4;
    default:
        return 1;
    }
}

uint32_t ObjCBridge::guestWideCString(const void* s, size_t unit, size_t limit) {
    if (!s || (unit != 2 && unit != 4)) return 0;
    // Through the first unit that is all zero, read a byte at a time: the
    // host's buffer is aligned for nothing in particular.
    const char* bytes = static_cast<const char*>(s);
    size_t n = 0;
    for (;; n += unit) {
        if (n + unit > limit) return 0;
        bool zero = true;
        for (size_t i = 0; i < unit; ++i) zero = zero && bytes[n + i] == 0;
        if (zero) break;
    }
    n += unit;
    // Kept under its bytes with the ending unit among them, which no string
    // of single bytes is kept under: that key has no zero in it. A copy that
    // was written over is left to whoever holds it, as in guestCString.
    const std::string key(bytes, n);
    auto it = guest_cstrings_.find(key);
    if (it != guest_cstrings_.end()) {
        const uint32_t at = it->second;
        if (at && memory_.isMapped(at) && memory_.regionEnd(at) >= static_cast<uint64_t>(at) + n &&
            memcmp(memory_.host(at), bytes, n) == 0)
            return at;
        guest_cstrings_.erase(it);
    }
    // Zeroed room after the end, as in guestCString.
    const size_t room = n + std::min<size_t>(2 * (n - unit), 256);
    uint32_t addr = allocGuest(room);
    if (addr) {
        memcpy(memory_.host(addr), bytes, n);
        memset(memory_.host(addr + static_cast<uint32_t>(n)), 0, room - n);
    }
    guest_cstrings_.emplace(key, addr);
    return addr;
}

uint32_t ObjCBridge::guestWordList(const std::vector<uint32_t>& words, uint32_t end) {
    const uint32_t at = allocGuest((words.size() + 1) * 4);
    if (!at) return 0;
    for (size_t i = 0; i < words.size(); ++i)
        memory_.write<uint32_t>(at + static_cast<uint32_t>(i) * 4, words[i]);
    memory_.write<uint32_t>(at + static_cast<uint32_t>(words.size()) * 4, end);
    return at;
}

uint32_t ObjCBridge::guestStringEncodings() {
    // Once per session: a member, since the array is in this session's
    // memory and the next session's is another.
    if (!string_encodings_) {
        // An NSStringEncoding is a word of the guest's, and none of the
        // host's has a bit above the thirty-second. The list ends at zero.
        std::vector<uint32_t> words;
        const NSStringEncoding* host = [NSString availableStringEncodings];
        for (; host && *host; ++host) words.push_back(static_cast<uint32_t>(*host));
        string_encodings_ = guestWordList(words, 0);
    }
    return string_encodings_;
}

// Tokens for the runtime's own metadata, which the guest passes back and
// never dereferences. The tag is the top bit: a guest pointer is an offset
// into a 4GB window, so nothing the guest could load from collides with one,
// and a token that reaches objectFor by mistake finds nothing rather than
// finding an object.
static constexpr uint32_t kOpaqueTag = 0x80000000u;
// What imp_implementationWithBlock hands back. Not an opaque handle: the guest
// passes it straight to class_addMethod, where a word that is not one of these
// has to still read as an ordinary guest function pointer -- so the two tags
// have to be distinguishable from each other as well as from a guest address.
static constexpr uint32_t kImpBlockTag = 0xc0000000u;

uint32_t ObjCBridge::methodHandle(const void* m, void* cls, bool class_method) {
    if (!m) return 0;
    // A class method's owner is the class's metaclass -- and a metaclass is
    // its own, which is the runtime's getMeta(): class_getClassMethod on a
    // metaclass looks in that metaclass, not in the root one above it. New
    // Relic asks it of objc_getMetaClass("NSURLConnection"); recorded as
    // NSObject's metaclass, the holder walk found nothing, the original
    // +sendSynchronousRequest:returningResponse:error: came back as zero,
    // and the guest's first request went to address zero.
    if (cls) {
        method_owner_[m] = class_method && !class_isMetaClass((Class)cls)
                               ? (void*)object_getClass((id)cls)
                               : cls;
    }
    return metadataHandle(m);
}

uint32_t ObjCBridge::opaqueHandle(const void* p) {
    if (!p) return 0;
    auto it = opaque_tokens_.find(p);
    if (it != opaque_tokens_.end()) return it->second;
    // Asked once, when the token is made, and the careful way: most of these
    // are not addresses that can be read. See opaqueThatIsNoObject.
    return mintOpaque(p, !isNativeObject(p));
}

// A token for a Method, an Ivar or an objc_property_t: what the runtime itself
// handed over as its own record of a class, which is no object and is not
// asked whether it is one.
//
// Asking was not free. The first word of a property is its name, of an ivar
// the address of its offset, of a method its selector, and each is an address
// isRegisteredClass has never seen: it answers one of those from the runtime's
// whole class list, a quarter of a millisecond and more with UIKit loaded. A
// guest that walked its class chain up to NSObject with class_copyPropertyList
// paid that once per property, seconds inside one call, while its main thread
// waited for the turn.
//
// Recorded as the test would have recorded it, so that what messageable()
// says of one is what it said: a pointer with the top bit set -- a runtime
// that signs its method lists hands a Method out as one -- reads as a tagged
// pointer there and was never put in the set, and is not put in it now.
uint32_t ObjCBridge::metadataHandle(const void* p) {
    if (!p) return 0;
    auto it = opaque_tokens_.find(p);
    if (it != opaque_tokens_.end()) return it->second;
    return mintOpaque(p, !(reinterpret_cast<uintptr_t>(p) >> 63));
}

uint32_t ObjCBridge::mintOpaque(const void* p, bool plain) {
    opaques_.push_back(p);
    uint32_t token = kOpaqueTag | static_cast<uint32_t>(opaques_.size());
    opaque_tokens_.emplace(p, token);
    if (plain) {
        const uint32_t bit = opaquePlainBit(p);
        std::lock_guard<std::mutex> held(opaque_plain_mutex_);
        opaque_plain_.insert(p);
        opaque_plain_bits_[bit >> 6].fetch_or(1ull << (bit & 63), std::memory_order_relaxed);
    }
    return token;
}
