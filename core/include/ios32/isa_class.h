// Which bits of an isa word are its class.
//
// The bridge reads an object's isa itself rather than asking object_getClass
// -- messageable() in objc_bridge.mm says why -- so it has to know where in
// the word the runtime keeps the class. objc4 packs it three ways on the
// hardware this runs on:
//
//   arm64e  an A12 and later, and every arm64 simulator: the class in bits
//           3-54, which is the mask 0x007ffffffffffff8
//   arm64   the phones and iPads before the A12: bits 3-35, with a constant
//           in 36-41 (magic, 0x1a, which is how a debugger tells a packed
//           isa from a pointer) and the retain count above that
//   x86_64  an Intel simulator, and Rosetta: bits 3-46, magic in 47-52
//
// The bridge had the first written in, at five sites, and it is the only one a
// simulator or a recent phone ever shows. On the other two it keeps the magic
// and names no class at all. So every object the bridge looked at had "no
// class this side can vouch for", the first of them a guest's own
// [[NSAutoreleasePool alloc] init], and on an iPad Pro (A9X) on iOS 16 no app
// started, on any build since September.
//
// So the runtime is asked. libobjc publishes the mask for debuggers as
// objc_debug_isa_class_mask, because a debugger has this problem exactly: the
// class of an object it must not message. It is in no header and is looked up
// rather than linked. On arm64e it answers 0x7ffffffffff8, narrower than the
// constant it replaces by the bits a signed isa keeps its signature in -- and
// in an arm64 process, which this is, those are clear: measured on this
// Mac's arm64 with Objective-C and Swift objects alike. Where it is missing,
// one fresh object's isa is read beside what object_getClass says of it, and
// the layout that agrees is the one in use.
#pragma once

#include <dlfcn.h>
#include <objc/runtime.h>

#include <cstdint>
#include <cstring>

namespace ios32 {

struct IsaClassMask {
    uintptr_t mask;
    const char* how;  // where the answer came from, for the log
};

// Read off an object rather than asked of the runtime.
//
// Widest first. On arm64e every one of these names the class of an object
// whose class is below 2^36 -- the bits above are clear there -- and only the
// widest keeps a class that is not. On the other two the wider masks keep the
// magic and fail, which is the very thing being looked for.
inline IsaClassMask isaClassMaskFromAnObject() {
    static const uintptr_t kLayouts[] = {
        0x007ffffffffffff8ull,  // arm64e
        0x00007ffffffffff8ull,  // x86_64
        0x0000000ffffffff8ull,  // arm64 before the A12
    };
    Class root = objc_getClass("NSObject");
    id probe = root ? class_createInstance(root, 0) : nil;
    if (!probe) return {kLayouts[0], "assumed: nothing could be asked"};
    uintptr_t raw = 0;
    const void* at = probe;
    std::memcpy(&raw, at, sizeof raw);
    const uintptr_t cls = reinterpret_cast<uintptr_t>(object_getClass(probe));
    object_dispose(probe);
    for (uintptr_t m : kLayouts) {
        if ((raw & m) == cls) return {m, "read off an object"};
    }
    return {kLayouts[0], "assumed: no layout this knows agreed"};
}

inline IsaClassMask findIsaClassMask() {
    if (const auto* published = static_cast<const uintptr_t*>(
            dlsym(RTLD_DEFAULT, "objc_debug_isa_class_mask"))) {
        if (*published) return {*published, "objc_debug_isa_class_mask"};
    }
    return isaClassMaskFromAnObject();
}

}  // namespace ios32
