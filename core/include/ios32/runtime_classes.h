// The runtime's own classes the bridge tells objects apart by, found through
// what the SDK publishes rather than looked up by name.
//
// Each of these is a class of the blocks runtime's or of CoreFoundation's that
// no header names: a block on the heap, the class every block descends from,
// the class an object of a CoreFoundation type with no Objective-C class of
// its own has, and the class of a compiled-in string literal.
// objc_getClass("__NSMallocBlock__") and its like would find each one, and so
// would linking a symbol no header declares; both ask the runtime for
// something it never published. What is asked here instead is an object the
// SDK says how to make -- a block, a copy of one made with Block_copy, a
// colour space, a CFSTR -- for its class. The answers are the same classes:
// m32run --runtime-classes asks each of these beside the class of the name,
// and the suite holds the two to each other
// (check_the_runtimes_classes_are_found_without_their_names).
//
// Objective-C++ without ARC, as the bridge and m32run's probes are compiled:
// the blocks below are a block in a frame and a copy of it only under manual
// reference counting.
#pragma once

#include <Block.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <objc/runtime.h>

namespace ios32 {

// A block in a frame, and a block that captures nothing. Block.h declares the
// storage of both classes, _NSConcreteStackBlock and _NSConcreteGlobalBlock,
// and the storage is the class: the compiler writes its address into every
// literal's isa.
inline Class stackBlockClass() {
    return reinterpret_cast<Class>(_NSConcreteStackBlock);
}

inline Class globalBlockClass() {
    return reinterpret_cast<Class>(_NSConcreteGlobalBlock);
}

// A block on the heap, whose storage Block.h does not declare: the class a
// block in a frame has once Block_copy has moved it there.
inline Class heapBlockClass() {
    static Class const heap = [] {
        int captured = 1;
        int (^in_frame)(void) = ^{ return captured; };
        int (^copied)(void) = Block_copy(in_frame);
        Class cls = object_getClass((id)copied);
        Block_release(copied);
        return cls;
    }();
    return heap;
}

// The class every block descends from: the nearest class above all three of
// the kinds. It used to be two above each -- __NSStackBlock__, then
// __NSStackBlock, then it, which is the chain a .NET runtime's literals were
// written against (see isStackBlockIsa) -- and on today's systems it is the
// one directly above; either way it is the one class the three share below
// the root.
inline Class blockBaseClass() {
    static Class const base = [] {
        const Class kinds[] = {stackBlockClass(), heapBlockClass(), globalBlockClass()};
        auto above = [](Class kind, Class candidate) {
            for (Class c = kind; c; c = class_getSuperclass(c)) {
                if (c == candidate) return true;
            }
            return false;
        };
        for (Class c = class_getSuperclass(kinds[0]); c; c = class_getSuperclass(c)) {
            if (above(kinds[1], c) && above(kinds[2], c)) return c;
        }
        return Class(nullptr);
    }();
    return base;
}

// The class CoreFoundation gives an object of a type that has no Objective-C
// class of its own -- every CoreGraphics object, and any CoreFoundation type
// that is not toll-free bridged. Read off a colour space, which is one.
inline Class plainCFTypeClass() {
    static Class const plain = [] {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        Class cls = space ? object_getClass((id)space) : Class(nullptr);
        CGColorSpaceRelease(space);
        return cls;
    }();
    return plain;
}

// What a compiled-in string literal's first word holds: the class record the
// linker binds __CFConstantStringClassReference to, which is the isa
// CoreFoundation recognises a constant string by. Read out of a literal of
// this side's own, which the compiler laid out the same way.
inline void* constantStringIsa() {
    static void* const isa = *reinterpret_cast<void* const*>(CFSTR(""));
    return isa;
}

// And the class the runtime answers for that isa.
inline Class constantStringClass() {
    static Class const cls = object_getClass((id)CFSTR(""));
    return cls;
}

}  // namespace ios32
