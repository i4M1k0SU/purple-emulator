// What the bridge finds or computes through what the SDK publishes, asked
// beside what the names it no longer uses answer. This is m32run, a tool for
// development that ships in nothing, so it may name what the bridge may not:
// the classes by their names, a data symbol no header declares, CoreFoundation's
// own hashes by dlsym.
//
// m32run --runtime-classes: each class of ios32/runtime_classes.h, and the
// class objc_getClass finds by the name the bridge used to ask it for. One
// line each, "label<TAB>the class's name<TAB>the same | DIFFERENT".
//
// m32run --cf-hash [list]: ios32::cfHashBytes and ios32::cfStringHashCString
// (ios32/cf_hash.h) against CoreFoundation's own CFHashBytes and
// CFStringHashCString, narrowed to the guest's 32 bits, on the same bytes: no
// bytes, short runs and long ones, lengths either side of the points where the
// string hash changes how much it reads, plain ASCII, bytes with the top bit
// set and every byte value above 0x7F alone. "label<TAB>agreed/asked", and the
// system encoding the process was given, which decides what CFStringHashCString
// makes of a byte above 0x7F. With "list", the encodings
// CFStringGetListOfAvailableEncodings names instead, one a line, so that the
// suite can run this once with each as the system encoding
// (__CF_USER_TEXT_ENCODING).
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <objc/runtime.h>

#include <cstdio>
#include <cstring>
#include <vector>

#include "ios32/cf_hash.h"
#include "ios32/runtime_classes.h"

// The heap block's storage, which only the blocks runtime's private header
// declares; the bridge no longer links it, and this is what it is held to.
extern "C" void* _NSConcreteMallocBlock[32];

namespace {

void sayClass(const char* label, Class found, const void* named, const void* also = nullptr) {
    const bool same = found && found == named && (!also || found == also);
    printf("%s\t%s\t%s\n", label, found ? class_getName(found) : "(none)",
           same ? "the same" : "DIFFERENT");
}

}  // namespace

int ios32RuntimeClassesProbe() {
    sayClass("a block in a frame", ios32::stackBlockClass(), objc_getClass("__NSStackBlock__"));
    sayClass("a block on the heap", ios32::heapBlockClass(), objc_getClass("__NSMallocBlock__"),
             (const void*)_NSConcreteMallocBlock);
    sayClass("a block that captures nothing", ios32::globalBlockClass(),
             objc_getClass("__NSGlobalBlock__"));
    sayClass("the class every block descends from", ios32::blockBaseClass(),
             objc_getClass("NSBlock"));
    sayClass("an object of a plain CoreFoundation type", ios32::plainCFTypeClass(),
             objc_getClass("__NSCFType"));
    sayClass("a compiled-in string literal", ios32::constantStringClass(),
             objc_getClass("__NSCFConstantString"));
    const void* reference = dlsym(RTLD_DEFAULT, "__CFConstantStringClassReference");
    printf("%s\t%s\t%s\n", "a literal's isa",
           reference ? "__CFConstantStringClassReference" : "(no such symbol)",
           reference && ios32::constantStringIsa() == reference ? "the same" : "DIFFERENT");
    return 0;
}

int ios32CfHashProbe(int argc, char** argv) {
    if (argc >= 3 && !strcmp(argv[2], "list")) {
        for (const CFStringEncoding* e = CFStringGetListOfAvailableEncodings();
             *e != kCFStringEncodingInvalidId; ++e)
            printf("%#x\n", (unsigned)*e);
        return 0;
    }
    using HashFn = CFHashCode (*)(const uint8_t*, CFIndex);
    const auto bytes_fn = (HashFn)dlsym(RTLD_DEFAULT, "CFHashBytes");
    const auto cstring_fn = (HashFn)dlsym(RTLD_DEFAULT, "CFStringHashCString");
    printf("system encoding\t%#x\n", (unsigned)CFStringGetSystemEncoding());
    if (!bytes_fn || !cstring_fn) {
        printf("CoreFoundation's own\tnot found\n");
        return 1;
    }
    // A xorshift's bytes, the same every run.
    uint32_t state = 0x2545F491u;
    auto next = [&] {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        return state;
    };
    static const size_t kLengths[] = {0,  1,  2,  3,  4,  5,  7,   8,   15,  16,  31,   32,   33,
                                      63, 64, 79, 80, 81, 95, 96,  97,  98,  99,  100,  127,  128,
                                      129, 191, 192, 255, 256, 257, 1000, 1001, 4096, 4097, 65537};
    enum Kind { kAscii, kAnyByte, kHighBytes, kAllOnes, kZeros };
    struct Tally {
        unsigned asked = 0, agreed = 0;
    } bytes_tally, cstring_tally, single_tally;
    auto compare = [&](Tally& t, HashFn real, uint32_t (*own)(const uint8_t*, size_t),
                       const char* what, const std::vector<uint8_t>& v) {
        ++t.asked;
        const uint32_t host = static_cast<uint32_t>(real(v.data(), static_cast<CFIndex>(v.size())));
        const uint32_t here = own(v.data(), v.size());
        if (host == here) {
            ++t.agreed;
        } else if (t.asked - t.agreed <= 3) {
            printf("%s of %zu bytes\thost %#x, here %#x\n", what, v.size(), host, here);
        }
    };
    for (size_t length : kLengths) {
        for (int kind = kAscii; kind <= kZeros; ++kind) {
            std::vector<uint8_t> v(length);
            for (uint8_t& b : v) {
                const uint32_t r = next();
                b = kind == kAscii      ? static_cast<uint8_t>(0x20 + r % 0x5F)
                    : kind == kAnyByte  ? static_cast<uint8_t>(r)
                    : kind == kHighBytes ? static_cast<uint8_t>(0x80 | r)
                    : kind == kAllOnes  ? uint8_t{0xFF}
                                        : uint8_t{0};
            }
            compare(bytes_tally, bytes_fn, ios32::cfHashBytes, "CFHashBytes", v);
            compare(cstring_tally, cstring_fn, ios32::cfStringHashCString, "CFStringHashCString", v);
        }
    }
    for (int b = 0x80; b < 0x100; ++b) {
        const std::vector<uint8_t> one{static_cast<uint8_t>(b)};
        compare(single_tally, cstring_fn, ios32::cfStringHashCString, "CFStringHashCString", one);
    }
    printf("CFHashBytes\t%u/%u\n", bytes_tally.agreed, bytes_tally.asked);
    printf("CFStringHashCString\t%u/%u\n", cstring_tally.agreed, cstring_tally.asked);
    printf("...each byte above 0x7F alone\t%u/%u\n", single_tally.agreed, single_tally.asked);
    return 0;
}
