// Part of core/src/bridge/objc_bridge.mm: a guest's own container callbacks,
// as CoreFoundation's.
//
// A program that keeps something CoreFoundation does not know in a CFArray, a
// CFDictionary, a CFSet or a CFBag gives it functions of its own: a retain
// and a release, run as a member goes in and comes out, and an equal and a
// hash, which say which member a key finds. A dictionary of C strings is
// looked up that way with a key made on the stack, whose address was never in
// it. When each is run, in what order and with which of two equal members is
// CoreFoundation's own matter, and is the same on iOS 9 and today
// (tests/data/device_containers_iphone5_ios9.txt). So it is left to do it:
// the host's container is made with callbacks of this side's that run the
// guest's, and every call on it, by a C function, by a send or by a
// framework, is then the device's.
//
// CoreFoundation tells a callback which member it is about and not which
// container, so a set of the guest's functions has host functions of its own:
// a slot, with four functions made for it. A guest has as many sets as it has
// kinds of container, a handful.
namespace {

constexpr int kContainerSlots = 64;

struct ContainerSlot {
    ObjCBridge::GuestContainerCallbacks guest;
    bool objects = false;
    uint64_t session = 0;  // the bridge's serial; 0 while the slot is unused
};
std::mutex g_container_slots_mutex;
ContainerSlot g_container_slots[kContainerSlots];

template <int kSlot>
struct ContainerSlotFunctions {
    static const void* retain(CFAllocatorRef, const void* value) {
        return ObjCBridge::containerRetains(kSlot, value);
    }
    static void release(CFAllocatorRef, const void* value) {
        ObjCBridge::containerReleases(kSlot, value);
    }
    static Boolean equal(const void* one, const void* other) {
        return ObjCBridge::containerFindsEqual(kSlot, one, other);
    }
    static CFHashCode hash(const void* value) {
        return ObjCBridge::containerHashes(kSlot, value);
    }
};

template <int... kSlot>
constexpr std::array<ObjCBridge::HostContainerCallbacks, sizeof...(kSlot)>
containerSlotFunctions(std::integer_sequence<int, kSlot...>) {
    return {{{&ContainerSlotFunctions<kSlot>::retain, &ContainerSlotFunctions<kSlot>::release,
              &ContainerSlotFunctions<kSlot>::equal, &ContainerSlotFunctions<kSlot>::hash}...}};
}
constexpr auto kContainerSlotFunctions =
    containerSlotFunctions(std::make_integer_sequence<int, kContainerSlots>());

// What a slot is for, and its session's bridge while that runs. A container
// may outlive the session that made it, in a pool or a leak, and is then one
// of plain pointers: nothing of the guest's is there to run.
ObjCBridge* containerSlot(int slot, ContainerSlot* found) {
    {
        std::lock_guard<std::mutex> held(g_container_slots_mutex);
        *found = g_container_slots[slot];
    }
    ObjCBridge* b = ObjCBridge::live();
    return b && b->serial() == found->session ? b : nullptr;
}

const void* containerPointer(uint32_t word) {
    return reinterpret_cast<const void*>(uintptr_t(word));
}

}  // namespace

bool ObjCBridge::hostContainerCallbacks(const GuestContainerCallbacks& guest, bool objects,
                                        HostContainerCallbacks* host) {
    *host = {};
    if (!guest.any()) return false;
    const uint64_t session = serial();
    std::lock_guard<std::mutex> held(g_container_slots_mutex);
    int at = -1;
    for (int i = 0; i < kContainerSlots; ++i) {
        const ContainerSlot& s = g_container_slots[i];
        if (s.session == session && s.objects == objects && s.guest.retain == guest.retain &&
            s.guest.release == guest.release && s.guest.equal == guest.equal &&
            s.guest.hash == guest.hash) {
            at = i;
            break;
        }
        // One never used before one of a session that is over, whose
        // containers may not all have gone.
        if (s.session != session && (at < 0 || (g_container_slots[at].session && !s.session)))
            at = i;
    }
    if (at < 0) {
        static std::atomic<bool> said{false};
        if (!said.exchange(true)) {
            NSLog(@"ios32: more than %d sets of container callbacks; a container with another "
                  @"holds plain pointers and runs none", kContainerSlots);
        }
        return false;
    }
    g_container_slots[at] = {guest, objects, session};
    *host = kContainerSlotFunctions[static_cast<size_t>(at)];
    // Nothing to run is nothing to call, but for the retain, which is also
    // where an object a send put in becomes the guest's word for it, and the
    // equal and hash that must then tell such words apart.
    if (!guest.release) host->release = nullptr;
    return true;
}

bool ObjCBridge::trapIsNamed(uint32_t trap, const char* name) const {
    if (!Loader::isTrap(trap)) return false;
    const uint32_t index = loader_.importIndexForTrap(trap);
    return index < loader_.imports().size() && loader_.imports()[index].symbol == name;
}

void ObjCBridge::fillStandardContainerCallbacks(uint32_t record, bool hashed, bool copies) {
    // The three that are the framework's own by their C names: with its
    // underscore, a name in quotes is a bridge written by hand to
    // tools/generate_bridges.py, and these are generated.
    const auto framework = [&](const char* name) {
        return loader_.trapForSymbol(std::string("_") + name);
    };
    const uint32_t fields[] = {
        0,
        loader_.trapForSymbol(copies ? "_ios32_collection_copy" : "_ios32_collection_retain"),
        loader_.trapForSymbol("_ios32_collection_release"),
        framework("CFCopyDescription"),
        framework("CFEqual"),
        hashed ? framework("CFHash") : 0,
    };
    for (uint32_t i = 0; i < (hashed ? 6u : 5u); ++i)
        memory_.write<uint32_t>(record + i * 4, fields[i]);
}

uint32_t ObjCBridge::containerWord(const void* value) {
    const uintptr_t v = reinterpret_cast<uintptr_t>(value);
    return v <= 0xFFFFFFFFu ? static_cast<uint32_t>(v) : handleFor(const_cast<void*>(value));
}

const void* ObjCBridge::containerObject(uint32_t word) {
    const void* object = nullptr;
    bool stood_for = false;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        stood_for = swift_proxies_.count(word) != 0;
    }
    if (stood_for || isHandle(word) || isImageLiteral(word) || shell_objects_.count(word)) {
        object = objectFor(word);
    } else if (word >= 0x1000 && !Loader::isTrap(word) && memory_.isMapped(word) &&
               memory_.regionEnd(word) >= uint64_t(word) + 8 && !isGuestBlockLiteral(word)) {
        // An instance whose first word is the guest's own class has a stand-in.
        object = guest_classes_.count(memory_.read<uint32_t>(word)) ? objectFor(word)
                                                                    : memory_.host(word);
    }
    return object && messageable(object) ? object : nullptr;
}

const void* ObjCBridge::containerMember(uint32_t word) {
    const void* object = containerObject(word);
    return object && handleFor(const_cast<void*>(object)) == word ? object : containerPointer(word);
}

// The value a container keeps: what the guest's retain answers, which need
// not be what it was given. A strdup is a common one.
const void* ObjCBridge::containerRetains(int slot, const void* value) {
    ContainerSlot s;
    ObjCBridge* b = containerSlot(slot, &s);
    if (!b) return value;
    const uint32_t word = b->containerWord(value);
    if (!s.guest.retain) return b->containerMember(word);
    uint64_t kept = word;
    std::string why;
    if (!b->callGuestPointer(s.guest.retain, {0, word}, {}, &kept, &why)) {
        NSLog(@"ios32: a container's retain %#x of %#x FAILED: %s", s.guest.retain, word,
              why.c_str());
        return b->containerMember(word);
    }
    return b->containerMember(static_cast<uint32_t>(kept));
}

// Run where CoreFoundation runs it: as a member comes out, and for each that
// is left when the container goes. That may be on a thread, or at a depth,
// the guest cannot be entered from, and it is then run from the main queue.
void ObjCBridge::containerReleases(int slot, const void* value) {
    ContainerSlot s;
    ObjCBridge* b = containerSlot(slot, &s);
    if (!b || !s.guest.release) return;
    const uint32_t fn = s.guest.release, word = b->containerWord(value);
    std::string why;
    if (b->callGuestPointer(fn, {0, word}, {}, nullptr, &why)) return;
    if (!refusedAtTheDoor(why)) {
        if (!b->shut_down_ && !b->died_)
            NSLog(@"ios32: a container's release %#x of %#x FAILED: %s", fn, word, why.c_str());
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        ContainerSlot now;
        if (ObjCBridge* later = containerSlot(slot, &now); later && now.guest.release == fn)
            later->callGuestPointer(fn, {0, word}, {}, nullptr, nullptr);
    });
}

// CFEqual and CFHash, where the guest's record names them, are asked of the
// objects the words stand for; and no function at all is the word itself.
bool ObjCBridge::containerFindsEqual(int slot, const void* one, const void* other) {
    if (one == other) return true;
    ContainerSlot s;
    ObjCBridge* b = containerSlot(slot, &s);
    if (!b) return false;
    const uint32_t first = b->containerWord(one), second = b->containerWord(other);
    if (first == second || !s.guest.equal) return first == second;
    if (Loader::isTrap(s.guest.equal)) {
        const void* a = b->containerObject(first);
        const void* c = b->containerObject(second);
        return a && c && CFEqual(a, c);
    }
    uint64_t same = 0;
    std::string why;
    if (!b->callGuestPointer(s.guest.equal, {first, second}, {}, &same, &why)) {
        NSLog(@"ios32: a container's equal %#x of %#x and %#x FAILED: %s", s.guest.equal, first,
              second, why.c_str());
        return false;
    }
    return (same & 0xFF) != 0;  // a Boolean, a byte of the register
}

CFHashCode ObjCBridge::containerHashes(int slot, const void* value) {
    ContainerSlot s;
    ObjCBridge* b = containerSlot(slot, &s);
    if (!b) return reinterpret_cast<uintptr_t>(value);
    const uint32_t word = b->containerWord(value);
    if (!s.guest.hash) return word;
    if (Loader::isTrap(s.guest.hash)) {
        const void* object = b->containerObject(word);
        return object ? CFHash(object) : word;
    }
    uint64_t hash = word;
    std::string why;
    if (!b->callGuestPointer(s.guest.hash, {word}, {}, &hash, &why)) {
        NSLog(@"ios32: a container's hash %#x of %#x FAILED: %s", s.guest.hash, word,
              why.c_str());
        return word;
    }
    return static_cast<uint32_t>(hash);
}
