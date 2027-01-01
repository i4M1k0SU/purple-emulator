// Part of core/src/bridge/objc_bridge.mm: the references to an object whose class Swift built and counts itself.
//
// Such an object's count is in its block, beside the class_t, and is moved by
// its own -retain and -release: libswiftCore's roots have them, and the
// runtime's objc_retain and objc_release send them. Compiled Swift uses both
// spellings on one object. A copy of an existential takes its reference with
// objc_retain and the variable it is copied to gives it back with
// swift_unknownRelease, which finds the class is Swift's and counts down by
// itself. With the first a call that did nothing, a string that went through
// an array of AnyObject was freed while the array had it, and the block was
// the next object's.
//
// So every one of the runtime's calls that takes or gives a reference asks here
// first and, for such an object, makes the guest's own method do it. Nothing of
// the host's is counted beside it: not the stand-in, whose one reference is the
// map's, and not the copy a Swift string is handed over as.
//
// A Swift class below one of Objective-C's has no such methods and none of
// this is for it.

}  // namespace ios32

// The release a pool owes an object of Swift's, made at the pump, as a block's
// is: see Ios32GuestBlockRelease.
@interface Ios32SwiftObjectRelease : NSObject {
@public
    ios32::ObjCBridge* _bridge;
    uint64_t _session;
    uint32_t _object;
}
@end

@implementation Ios32SwiftObjectRelease
- (void)dealloc {
    ios32::ObjCBridge::releaseSwiftObjectLaterIn(_bridge, _session, _object);
    [super dealloc];
}
@end

namespace ios32 {

ObjCBridge::SwiftCounting ObjCBridge::swiftCounting(uint32_t word) {
    if (!swift_present_ || !word || isHandle(word) || Loader::isTrap(word) || !memory_.isMapped(word) ||
        memory_.regionEnd(word) < static_cast<uint64_t>(word) + 8) {
        return {};
    }
    const uint32_t isa = memory_.read<uint32_t>(word);
    if (!isa || !memory_.isMapped(isa) ||
        memory_.regionEnd(isa) < static_cast<uint64_t>(isa) + kClassData + 4) {
        return {};
    }
    // The two low bits say Swift built the class, as they do to
    // materialiseClass; a metaclass has neither, so that a class is no object
    // of this kind. Of an instance of the host's in the window, whose first
    // word is half a pointer, they say nothing.
    if (!(memory_.read<uint32_t>(isa + kClassData) & 3u) || messageable(memory_.base() + word) ||
        countsStandInFor(word)) {
        return {};
    }
    std::lock_guard<std::mutex> lock(swift_counting_mutex_);
    auto known = swift_counting_.find(isa);
    if (known != swift_counting_.end()) return known->second;
    SwiftCounting own{guestImpByWalking(word, "retain", nullptr), guestImpByWalking(word, "release", nullptr),
                      guestImpByWalking(word, "retainWeakReference", nullptr)};
    if (!own.retain || !own.release) own = {};
    swift_counting_.emplace(isa, own);
    return own;
}

bool ObjCBridge::countSwiftObject(uint32_t word, bool up) {
    const SwiftCounting own = swiftCounting(word);
    if (!own.retain) return false;
    std::string why;
    if (!callGuestPointer(up ? own.retain : own.release, {word, guestSelector(up ? "retain" : "release")}, {},
                          nullptr, &why) &&
        !shut_down_ && !died_) {
        NSLog(@"ios32: -%s of the Swift object %#x FAILED: %s", up ? "retain" : "release", word, why.c_str());
    }
    return true;
}

bool ObjCBridge::takeSwiftObjectIfAlive(uint32_t word) {
    const SwiftCounting own = swiftCounting(word);
    if (!own.retain_weak) return countSwiftObject(word, true);
    uint64_t took = 0;
    return callGuestPointer(own.retain_weak, {word, guestSelector("retainWeakReference")}, {}, &took, nullptr) &&
           (took & 0xFFu);
}

void ObjCBridge::autoreleaseSwiftObject(uint32_t word) {
    Ios32SwiftObjectRelease* end = [[Ios32SwiftObjectRelease alloc] init];
    end->_bridge = this;
    end->_session = serial_;
    end->_object = word;
    [end autorelease];
}

void ObjCBridge::releaseSwiftObjectLaterIn(ObjCBridge* maker, uint64_t session, uint32_t word) {
    ObjCBridge* b = live();
    if (!b || b != maker || b->serial() != session || b->shut_down_ || b->died_) return;
    std::lock_guard<std::mutex> held(b->deferred_block_mutex_);
    b->deferred_block_releases_.push_back({word, false, false, true});
    b->deferred_block_waiting_.store(true, std::memory_order_release);
}
