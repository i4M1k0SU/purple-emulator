// The compile-time half of the generated C bridges.
//
// The generator does not classify types. It emits a call in C++ and lets the
// *host compiler*, which has the real SDK declaration, decide the host side:
//
//     IOS32_GEN(CGContextSetLineWidth, 'v', 'h', 'c')
//
// Everything about the host argument -- that it is a `CGContextRef`, that the
// second is a `double` -- comes from `decltype` of the function itself, so no
// signature is ever written down twice and none can drift from the SDK. What
// the generator supplies is the one thing the host type cannot say: how wide
// the value is *in the guest*.
//
// Two host types collapse where the guest's do not, and both are settled by
// the spelling in the header rather than by anything visible here:
//
//   * `long`, `NSInteger`, `size_t`, `CFIndex` are four bytes in the guest and
//     eight here -- and so is `long long`, which is eight in both. 'n' against
//     'q'.
//   * `CGFloat` is four bytes in the guest and eight here -- and so is
//     `double`, which is eight in both. 'c' against 'q'.
//
// A type this cannot represent does not marshal wrongly: it fails to compile.
// That is the whole reason to generate rather than to walk a signature at run
// time. Every branch below ends in a static_assert, and the generator applies
// the same rules when it decides what to emit, so the two can only disagree by
// one of them being wrong -- and then the build stops.
#pragma once

#include <TargetConditionals.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#if __has_include(<CoreMedia/CMTimeRange.h>)
#include <CoreMedia/CMTimeRange.h>
#endif
// The shapes that need Objective-C to be declared at all. The generated file
// is always compiled as Objective-C++, so it has them; the plain C++ probe in
// m32run does not, and does not use them either.
#ifdef __OBJC__
#include <Foundation/Foundation.h>
#if TARGET_OS_IPHONE && __has_include(<UIKit/UIKit.h>)
#include <UIKit/UIKit.h>
#endif
#endif

#include <complex>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

// SecRandom.h's opaque source, named here so that the null-token rule below
// can recognise it whether or not Security's headers were included first.
struct __SecRandom;
#include <type_traits>
#include <utility>

#include <dlfcn.h>

#include "ios32/cpu.h"
#include "ios32/fp_mode.h"
#include "ios32/generated_bridge.h"
#include "ios32/guest_memory.h"
#include "ios32/objc_bridge.h"

namespace ios32 {
namespace gen {

// A mirrored argument whose guest memory is not all there: `bytes` from `at`
// run off the end of what the guest has mapped, or the count beside the
// pointer is one no caller means. Declared here and defined in the generated
// file for the reason noteAbsentSymbol is -- it is the one translation unit
// that is always Objective-C++ -- and one line per symbol for the same reason.
void noteShortRun(const char* symbol, unsigned arg, uint32_t at, uint64_t bytes);

// A callback thunk that did not enter the guest, and why: it was reached on a
// thread or at a time that has no call behind it, the callee handed it
// something other than the context the guest gave, or the guest's function
// did not run to its end. Defined beside the two above and one line per
// symbol like them. See CallbackShape, further down.
void noteCallback(const char* symbol, const char* what);

// The guest's outgoing argument list: r0-r3, then the stack, four bytes at a
// time. Generic AAPCS would round a 64-bit value up to an even register and
// pad the stack to eight; iOS aligns it to four, so nothing is skipped -- the
// same rule the hand-written bridges read arguments under, and lseek is its
// plainest witness (see the Args class in libc_bridge.mm).
//
// Floating point comes through here too. Apple's armv7 convention passes it in
// the core registers, which is visible in guest code as the `vmov r0, s0` that
// precedes every one of these calls.
class Frame {
public:
    Frame(Interpreter& interpreter, GuestMemory& memory, ObjCBridge& objc)
        : cpu_(interpreter.cpu()), memory_(memory), objc_(objc) {}

    uint32_t next() {
        ++taken_;
        if (core_ < 4) return cpu_.r[core_++];
        uint32_t v = memory_.read<uint32_t>(cpu_.sp() + stack_);
        stack_ += 4;
        return v;
    }

    // The symbol this frame is answering, for a refusal to name. Set by the
    // dispatcher; null is survivable and only costs the name in the log.
    void named(const char* symbol) { symbol_ = symbol; }

    // A token argument that this side never gave out.
    //
    // Not an error the guest made and not one that can be answered: a token is
    // an address on this side, and a word that is not one of ours is not a
    // token that resolves badly -- it is not a token. Handing it over is a
    // fault inside the framework, above this bridge's boundary, and it takes
    // the launcher with the app.
    //
    // It is nearly always the same cause. The guest called something to
    // *produce* the token, that something is not bridged, and the trap it got
    // instead came back here as an argument. A guest can import six of
    // Security's functions of which two are answered -- SecKeyGetBlockSize is
    // one, and SecItemCopyMatching, which is where a key comes from, is not.
    // Answering the consumer of a family whose producer traps is worse than
    // answering neither: a trap stops the guest where it can be seen.
    //
    // So the call is not made. What the guest gets is zero, which is what it
    // would have got had this symbol never been bridged at all -- so this can
    // only ever be an improvement on the alternative it replaces.
    // Zero but for a Security call that answers a status, where zero would
    // say the call succeeded: see refusedAnswer.
    void refuse(uint32_t word) {
        if (refused_) return;
        refused_ = true;
        refused_word_ = word;
        refused_arg_ = taken_;
    }
    // The same refusal, for a call there is nothing on the other side of.
    //
    // The SDK declared this function and the running system does not export
    // it, so the weak reference resolved to null -- see IOS32_GEN below and
    // gen::noteAbsentSymbol. Said first and by itself: a call that cannot be
    // made has nothing to say about its arguments, and a token that looks
    // wrong to a symbol that is not there is not what the reader needs told.
    void absent() {
        if (refused_) return;
        refused_ = true;
        absent_ = true;
    }
    bool refused() const { return refused_; }
    // A buffer the callee only reads, given as null with a length that says
    // there is something in it -- argument `arg` in declaration order. On a
    // device the callee reads address zero and the app ends there; here the
    // same read is a host address and the launcher ends with it. Refused, the
    // guest goes on with nothing done and stops at its own next use of the
    // null, which is where a device would have left it. See
    // detail::nullInputWithLength.
    void refuseNullInput(unsigned arg) {
        if (refused_) return;
        refused_ = true;
        null_input_ = true;
        refused_arg_ = arg;
    }
    // A pointer whose pointee has to be copied, where the copy would read past
    // what the guest has mapped. Reading it anyway is a host fault with the
    // guest's handler disarmed; refused, the guest goes on with nothing done,
    // which is what the unbridged import left it. See detail::mirrorIn.
    void refuseRun(unsigned arg, uint32_t at, uint64_t bytes) {
        if (refused_) return;
        refused_ = true;
        short_run_ = true;
        refused_arg_ = arg;
        refused_word_ = at;
        short_bytes_ = bytes;
    }
    // How many words have been taken, which is the 1-based position of the
    // argument argIn is converting right now. See the null receiver in argIn.
    unsigned taken() const { return taken_; }
    // A callback argument that is no callback: null where the SDK does not
    // say it may be, or a word that is neither code the guest has mapped nor
    // a block. The callee would branch through it. `why` is a literal.
    void refuseCallback(const char* why) {
        if (refused_) return;
        refused_ = true;
        callback_why_ = why;
    }
    void reportRefusal() {
        if (absent_) {
            noteAbsentSymbol(symbol_);
        } else if (callback_why_) {
            noteCallback(symbol_, callback_why_);
        } else if (short_run_) {
            noteShortRun(symbol_, refused_arg_, refused_word_, short_bytes_);
        } else if (null_input_) {
            objc_.noteNullInput(symbol_, refused_arg_);
        } else if (refused_kind_) {
            objc_.noteWrongKindToken(symbol_, refused_arg_, refused_word_,
                                     refused_kind_);
        } else {
            objc_.noteRefusedToken(symbol_, refused_arg_, refused_word_);
        }
    }
    void watchToken(uint32_t word, const void* to) {
        objc_.watchTokenArgument(symbol_, taken_, word, to);
    }
    // Whether the argument just read is SecTrustCreateWithCertificates'
    // policies given as an array with nothing in it, which is given on as no
    // policies at all.
    //
    // Security of the guest's era took an empty array there and made the
    // trust, with the basic X.509 policy a null gets; today's answers
    // errSecParam and writes no trust. A guest that makes its licence's trust
    // with `[NSArray array]` for the policies gets no trust back, the word left
    // in its local goes on to SecTrustCopyPublicKey as a trust and the key from
    // that to SecKeyRawVerify, and both are refused.
    bool emptyPolicies(const void* p) {
        if (taken_ != 2 || !symbol_ || strcmp(symbol_, "_SecTrustCreateWithCertificates") != 0)
            return false;
        if (CFGetTypeID(static_cast<CFTypeRef>(p)) != CFArrayGetTypeID() ||
            CFArrayGetCount(static_cast<CFArrayRef>(p)) != 0)
            return false;
        objc_.noteEmptyPolicies();
        return true;
    }
    // What a call that was not made answers in its return word.
    //
    // Zero for all but one family: a null token, a zero count, false. A
    // Security function that returns an OSStatus answers errSecParam, which is
    // what Security itself says of a reference that is not one. Zero there is
    // errSecSuccess, and the status is the whole of what such a call says: a
    // SecKeyRawVerify refused for a key that is no key read as a signature
    // that verified. By the return type and the name: Security's Boolean and
    // bool answers are false at zero already, and its counts and tokens
    // nothing.
    template <class Ret>
    uint32_t refusedAnswer() const {
        // OSStatus, which is an int here; and errSecParam.
        if constexpr (std::is_same<Ret, int>::value) {
            if (symbol_ && strncmp(symbol_, "_Sec", 4) == 0) return static_cast<uint32_t>(-50);
        }
        return 0;
    }
    // A null-callbacks array of handles, as the objects they name, for a
    // framework that is about to read it as objects. Not for CoreFoundation's
    // own container calls, which act on the container itself -- appending to
    // or removing from a stand-in would do it to the wrong array -- nor for
    // the ones that take any CFType as the thing itself. See
    // ObjCBridge::plainArrayAsObjects and actsOnTheContainer.
    const void* objectsIfPlain(const void* p) {
        if (!objc_.anyPlainContainers() || actsOnTheContainer(symbol_)) return p;
        return objc_.plainArrayAsObjects(p);
    }
    // Whether a call is about the container it is handed rather than what is
    // in it.
    //
    // It used to be every CoreFoundation call, which took in the ones that read
    // an array as its contents: CFStringCreateByCombiningStrings over an array
    // made with null callbacks read the guest's words in it as strings, and the
    // first constant string's address ended the launcher. What acts on the
    // container is CF's four container families and the calls that take any
    // CFType as itself -- a retain or release, an equality, a description.
    static bool actsOnTheContainer(const char* symbol) {
        if (!symbol || strncmp(symbol, "_CF", 3) != 0) return false;
        const char* rest = symbol + 3;
        for (const char* family : {"Array", "Dictionary", "Set", "Bag"}) {
            if (strncmp(rest, family, strlen(family)) == 0) return true;
        }
        for (const char* itself : {"Retain", "Release", "Autorelease", "MakeCollectable",
                                   "Equal", "Hash", "GetTypeID", "GetRetainCount",
                                   "GetAllocator", "CopyDescription", "Show"}) {
            if (strcmp(rest, itself) == 0) return true;
        }
        return false;
    }
    // The same refusal, for a token that is one and is the wrong one. Kept
    // apart from refuse() only in what the line says: the cause is the same
    // and the answer is the same.
    void refuseKind(uint32_t word, const void* to) {
        if (refused_) return;
        refused_ = true;
        refused_word_ = word;
        refused_arg_ = taken_;
        refused_kind_ = to;
    }
    uint64_t next64() {
        uint64_t lo = next();
        return lo | (static_cast<uint64_t>(next()) << 32);
    }

    void ret(uint32_t v) { cpu_.r[0] = v; }
    // Sixteen bytes, which is one thing only: a vector. See argIn's 'V'.
    void ret128(const uint32_t w[4]) {
        for (unsigned i = 0; i < 4; ++i) cpu_.r[i] = w[i];
    }
    void ret64(uint64_t v) {
        cpu_.r[0] = static_cast<uint32_t>(v);
        cpu_.r[1] = static_cast<uint32_t>(v >> 32);
    }

    GuestMemory& memory() { return memory_; }
    ObjCBridge& objc() { return objc_; }

    // The function this frame calls, said by invoke() before it reads an
    // argument, for the one question answer() asks of it.
    void calling(const void* fn) { callee_ = fn; }

    // A float, a double or a CGFloat the callee answered, as the device left
    // it: a denormal the zero of its sign where the caller's FPSCR has FZ (see
    // frameworkAnswer in fp_mode.h) -- the return word, and each field of a
    // struct answered by value. But libm's (libsystem_m) as it came: the
    // device's asinh, atanh, expm1, expm1f, log1pf and sinhf answered a
    // denormal argument with itself under FZ, nextafter and remainder a
    // denormal they made (libc.math.*.launch), and libm's other answers are
    // the loop's, measured a function at a time (imports/libm.rs). Which
    // library the callee is in is asked only of a denormal under FZ, which is
    // nearly never.
    template <class T>
    T answer(T v) const {
        if (!isDenormal(v) || !guestFlushesToZero(cpu_) || calleeIsLibm()) return v;
        return flushedAnswer(v);
    }
    bool calleeIsLibm() const {
        Dl_info info;
        return callee_ && dladdr(callee_, &info) && info.dli_fname &&
               strstr(info.dli_fname, "/libsystem_m.dylib") != nullptr;
    }

    // Said by IOS32_GEN_OUTSIDE before the call: the SDK function this frame
    // answers belongs to a family whose calls are made outside the bridge's
    // section. And by IOS32_GEN_WAITS: it may also not return until another
    // thread has done something for it, so the turn is lent as well. See
    // detail::callOutside for what each changes.
    void madeOutsideTheSection() { outside_ = true; }
    void waitsForAnotherThread() { outside_ = waits_ = true; }
    bool outside() const { return outside_; }
    bool waits() const { return waits_; }

    // A slot the callee writes a token into: `CFErrorRef *`, `CMFormatDescriptionRef *`,
    // and a hundred more that are how CoreFoundation and CoreMedia hand back
    // a second answer.
    //
    // The guest's slot is four bytes and holds a handle; this host's is eight
    // and holds an address, so the two cannot be the same memory and a copy
    // has to live somewhere for the length of the call. Here, because a local
    // in argIn would be gone before the callee ran.
    //
    // Read in as well as written back. Nothing in the signature says which
    // direction one of these goes, and doing both is right for all three: an
    // in-out slot arrives translated, a pure out slot is overwritten before
    // anyone looks, and a pure in slot is as it was filled, which is not
    // written back. Nor is an out slot the callee left alone, as nearly every
    // call leaves its error when it succeeds; see ObjCBridge::slotObject.
    static constexpr unsigned kSlots = 4;

    void** slot(uint32_t at) {
        slot_at_[slots_] = at;
        slot_was_[slots_] = slot_value_[slots_] =
            at && memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4
                ? objc_.slotObject(memory_.read<uint32_t>(at))
                : nullptr;
        return &slot_value_[slots_++];
    }

    // What the callee left in the slots, back in the guest's terms. The bounds
    // check is the one the Writer makes for the same reason: bridge code runs
    // with the guest fault handler disarmed, so a dropped write is survivable
    // and a fault is not.
    void flushSlots() {
        for (unsigned i = 0; i < slots_; ++i) {
            const uint32_t at = slot_at_[i];
            if (at && slot_value_[i] != slot_was_[i] &&
                memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4) {
                memory_.write<uint32_t>(at, slot_value_[i]
                                             ? objc_.handleFor(slot_value_[i])
                                             : 0);
            }
        }
        slots_ = 0;
    }
    // The slots as a creation that made nothing leaves them: null, whatever
    // the guest had in them. See detail::madeWithNullAllocator.
    void clearSlots() {
        for (unsigned i = 0; i < slots_; ++i) slot_value_[i] = nullptr;
    }
    void noteNullAllocator() { objc_.noteNullAllocator(symbol_); }

    // A pointee the two sides lay out differently, for the length of one call.
    //
    // The slots above are the same idea for one word that holds a token. This
    // is the general case: a `vImage_Buffer *` is sixteen bytes in the guest
    // and thirty-two here, a `CFIndex *` four and eight, so the callee cannot
    // be pointed at the guest's bytes and has to be handed a copy in this
    // host's layout -- built before the call, and for a pointer to non-const
    // written back after it. What converts each field is Mirror<T>, further
    // down; what is kept here is only where the copy came from and how to put
    // it back.
    //
    // A fixed number, like the slots and for the same reason: the generator
    // refuses a signature with more, and invoke() asserts the bound again.
    static constexpr unsigned kMirrors = 8;
    struct MirrorRec {
        uint32_t guest;   // where the guest's own copy lies, or null
        uint32_t count;   // how many elements were converted
        unsigned arg;     // the word it arrived as, for a refusal to name
        void* host;
        void (*out)(Frame&, uint32_t guest, void* host, uint32_t count);
    };
    // The address is taken off the word stream where the argument stands; the
    // copy is made once every argument has been read, because how long a run
    // is may be an argument that comes after the pointer.
    void deferMirror(uint32_t guest) {
        mirrors_[mirrors_n_++] = MirrorRec{guest, 0, taken_, nullptr, nullptr};
    }
    MirrorRec& mirrorRec(unsigned k) { return mirrors_[k]; }
    // The guest's function pointer or block, where an argument is a callback.
    // Only the word, taken where the argument stands; what the callee is
    // handed in its place is decided by invokeCb once the rest are read. One,
    // because the generator refuses a call with two.
    void deferCallback(uint32_t word) { callback_word_ = word; }
    uint32_t callbackWord() const { return callback_word_; }
    // Where the caller's stack stands. The words below it are nobody's for as
    // long as this call lasts -- a guest function entered from inside it runs
    // on a slice of its own, see ObjCBridge::callGuest -- which makes them the
    // one piece of guest memory whose lifetime is exactly the call's. A
    // callback's `bool *stop` is lent a cell there.
    uint32_t callerSp() const { return cpu_.sp(); }
    // What the callee left in each copy that it was allowed to write, back in
    // the guest's layout. A copy made for a pointer to const has no `out`.
    void flushMirrors() {
        for (unsigned i = 0; i < mirrors_n_; ++i) {
            MirrorRec& r = mirrors_[i];
            if (r.host && r.out) r.out(*this, r.guest, r.host, r.count);
        }
    }
    ~Frame() {
        for (unsigned i = 0; i < mirrors_n_; ++i) free(mirrors_[i].host);
    }

private:
    CpuState& cpu_;
    GuestMemory& memory_;
    ObjCBridge& objc_;
    uint32_t core_ = 0, stack_ = 0;
    // Words taken, so that a refusal can say which argument it was. The count
    // and not the declared index: a 64-bit argument is two words and a struct
    // by value is as many as it is wide, and what the log has to name is the
    // one the reader can find in the disassembly.
    unsigned taken_ = 0;
    const char* symbol_ = nullptr;
    const void* callee_ = nullptr;
    bool refused_ = false;
    bool absent_ = false;
    bool null_input_ = false;
    uint32_t refused_word_ = 0;
    unsigned refused_arg_ = 0;
    const void* refused_kind_ = nullptr;
    void* slot_value_[kSlots] = {};
    void* slot_was_[kSlots] = {};
    uint32_t slot_at_[kSlots] = {};
    unsigned slots_ = 0;
    bool short_run_ = false;
    uint64_t short_bytes_ = 0;
    // Only the first mirrors_n_ are ever looked at, so the rest are not
    // initialised: most calls have none and a frame is built for every call.
    MirrorRec mirrors_[kMirrors];
    unsigned mirrors_n_ = 0;
    uint32_t callback_word_ = 0;
    const char* callback_why_ = nullptr;
    bool outside_ = false;
    bool waits_ = false;
};

// One struct passed by value, in the guest's terms. Named here because argIn
// reaches for it; the shapes themselves are further down, next to the note on
// why they cannot be worked out from either side alone.
template <class T> struct ByValue;

// One pointee the two sides lay out differently, field by field. The generated
// file writes one of these per struct; the scalars are further down, with the
// note on how a copy is made and put back.
template <class T, class = void> struct Mirror;

namespace detail {

// A dependent false, so a static_assert in an untaken `if constexpr` branch
// only fires for the instantiation that reached it.
template <class...> constexpr bool never = false;

// What an enumerator is really stored as. An NS_ENUM over NSUInteger is eight
// bytes here and four in the guest, so the width question is asked of the
// underlying type and not of the enum.
template <class T, bool = std::is_enum<T>::value> struct Storage { using type = T; };
template <class T> struct Storage<T, true> { using type = typename std::underlying_type<T>::type; };
template <class T> using StorageT = typename Storage<T>::type;

// Whether the pointee is a type this side knows the size of.
//
// This is what separates a handle from an address without a list of names.
// CF/CG-style opaque types are pointers to a struct that is never defined --
// `typedef struct CGContext *CGContextRef;` with no `struct CGContext { ... }`
// anywhere -- while everything the guest holds memory for points to a type
// whose definition is right there in the header. An Objective-C interface
// answers false here too, which is the right answer for the same reason.
template <class T, class = void> struct Complete : std::false_type {};
template <class T> struct Complete<T, decltype(void(sizeof(T)))> : std::true_type {};

// Pointee types whose bytes mean the same thing on both sides.
//
// A pointer argument is handed to the host as a guest address plus the window
// base, so the host reads the guest's own bytes in place. That is only sound
// where the two agree on what those bytes are, and it is exactly where the
// tempting cases are wrong: a `CGPoint*` is two floats over there and two
// doubles here, a `long*` is four bytes against eight, a `char**` is an array
// of four-byte pointers against eight. None of those can be pointed at; they
// have to be copied. So the set is the scalars that are laid out identically.
// What is outside it is not 'p' at all: the generator tags it as a pointee to
// copy -- see Mirror, further down -- where the signature says how many there
// are to copy, and refuses it where the signature does not.
//
// The generated file adds struct pointees to this set -- AudioStreamBasicDescription
// and its neighbours, which are made only of fixed-width fields and so occupy
// the same bytes in the same order on both sides. Not decided here, because
// this side cannot see the guest's layout; the generator compares what clang
// says about the record on each target, field offset by field offset, and
// emits a sizeof assertion next to each specialisation so that this host's own
// half of that comparison is checked again when the file is built.
template <class T> struct SameBytes : std::false_type {};
template <class T> struct SameBytes<const T> : SameBytes<T> {};
template <class T> struct SameBytes<volatile T> : SameBytes<T> {};
template <class T> struct SameBytes<const volatile T> : SameBytes<T> {};
#define IOS32_GEN_SAME_BYTES(T) \
    template <> struct SameBytes<T> : std::true_type {}
IOS32_GEN_SAME_BYTES(char);
IOS32_GEN_SAME_BYTES(signed char);
IOS32_GEN_SAME_BYTES(unsigned char);
IOS32_GEN_SAME_BYTES(short);
IOS32_GEN_SAME_BYTES(unsigned short);
IOS32_GEN_SAME_BYTES(int);
IOS32_GEN_SAME_BYTES(unsigned int);
IOS32_GEN_SAME_BYTES(long long);
IOS32_GEN_SAME_BYTES(unsigned long long);
IOS32_GEN_SAME_BYTES(float);
IOS32_GEN_SAME_BYTES(double);
IOS32_GEN_SAME_BYTES(bool);
// A `long double` is a double on both of these -- see argIn's 'q' -- so a
// pointer to one is a pointer to the same eight bytes. The assertion is what
// says so: on a target where it is sixteen this stops the build.
IOS32_GEN_SAME_BYTES(long double);
static_assert(sizeof(long double) == 8, "a long double is not a double here");
// C's complex numbers are two of their real type and nothing else, on both
// sides: BLAS takes runs of them and reads them where they lie.
IOS32_GEN_SAME_BYTES(_Complex float);
IOS32_GEN_SAME_BYTES(_Complex double);
// And the same two as vForce spells them once its header is read as C++,
// which the language requires to be that pair of reals and nothing more.
IOS32_GEN_SAME_BYTES(std::complex<float>);
IOS32_GEN_SAME_BYTES(std::complex<double>);
// Four singles or four 32-bit integers as one sixteen-byte vector: vForce's
// vFloat, vUInt32 and vSInt32. The elements are the same bytes on both sides
// and the vector is nothing but four of them in order, lowest first, on two
// little-endian targets. These three and no others, because these are the
// three the generator has compared element by element; a vector it has not
// is not in the set, and a pointer to one or one by value fails to compile.
IOS32_GEN_SAME_BYTES(float __attribute__((__vector_size__(16))));
IOS32_GEN_SAME_BYTES(int __attribute__((__vector_size__(16))));
IOS32_GEN_SAME_BYTES(unsigned int __attribute__((__vector_size__(16))));
#undef IOS32_GEN_SAME_BYTES

// A pointee the guest can own memory for. `void` is here rather than in the
// set above because it has no bytes to agree about: a `void*` is the byte
// buffer libc means by it everywhere, and its length is the caller's business.
//
// An enumeration is the bytes of what it is stored as. One over `int` or
// UInt32 is four bytes on both sides; one over NSInteger is `long` underneath,
// which is not in the set above, and so answers no here exactly as a `long *`
// does.
template <class P>
constexpr bool sameBytes() {
    // A row of a fixed length is as many of its element and nothing else:
    // `const float (*)[2]` points at pairs of floats.
    using Q = typename std::remove_cv<
        typename std::remove_all_extents<P>::type>::type;
    if constexpr (std::is_enum<Q>::value) {
        return SameBytes<typename std::underlying_type<Q>::type>::value;
    } else {
        return SameBytes<Q>::value;
    }
}
template <class P>
constexpr bool addressable() {
    if constexpr (std::is_void<typename std::remove_cv<P>::type>::value) {
        return true;
    } else if constexpr (Complete<P>::value) {
        return sameBytes<P>();
    } else {
        return false;
    }
}

// What CoreFoundation would say a token of this type is.
//
// A token that resolves is the ordinary case and says nothing when it works --
// and a handle for the wrong kind of object resolves perfectly. A guest hands
// -[NSMutableDictionary] to SecKeyGetBlockSize, because SecItemCopyMatching,
// which is where a key comes from, is not bridged: the guest asked, got a
// trap, and passed on what it had. Security dereferences it as a key and the
// process ends, above this bridge's boundary, launcher and all.
//
// CoreFoundation writes the answer down for every type that has one --
// SecKeyGetTypeID, CFStringGetTypeID, CGImageGetTypeID, a hundred and
// thirty-odd of them -- so this is not a judgement about what the guest meant.
// The generator emits one specialisation per token type it found the function
// for, and everything else keeps the default of nought, which means no claim.
template <class P>
struct TokenKind {
    static unsigned long want() { return 0; }
};

// Emitted by tools/generate_bridges.py, one per token type whose SDK declares an
// <X>GetTypeID beside it.
#define IOS32_GEN_TYPEID(P, fn)                                    \
    template <>                                                    \
    struct ::ios32::gen::detail::TokenKind<P> {                    \
        static unsigned long want() { return fn(); }               \
    }

// A pointee that is a token for something native, never memory. `void` is
// here too, for the handful of CF types that desugar to `const void *` --
// CFTypeRef is the one that matters -- which is why the generator has to name
// those by spelling and cannot leave the question to this side alone.
template <class P>
constexpr bool tokenised() {
    return !Complete<P>::value;
}

// The CoreFoundation types that are never a meaningful null, in whatever
// position they arrive. The first-argument rule in argIn is about what a
// function is *about*, and for a creation function that is the argument after
// the allocator: CFSocketCreateRunLoopSource(NULL, socket, 0) dereferences the
// socket. A guest reaches that with the null CFSocketCreate answers here --
// on purpose, see objc_bridge.mm -- and GCDAsyncSocket did, without
// checking, and took the launcher down inside CoreFoundation. Named by type
// rather than by position because the second argument of most creation
// functions is meaningfully nullable: CFStringCreateWithFormat's format
// options are, and refusing those would refuse every formatted string.
template <class P>
constexpr bool neverNull() {
    using Q = typename std::remove_cv<P>::type;
    return std::is_same<Q, __CFSocket>::value || std::is_same<Q, __CFRunLoop>::value ||
           std::is_same<Q, __CFRunLoopSource>::value ||
           std::is_same<Q, __CFRunLoopTimer>::value ||
           std::is_same<Q, __CFRunLoopObserver>::value ||
           std::is_same<Q, __CFMachPort>::value ||
           std::is_same<Q, __CFFileDescriptor>::value;
}

template <class T>
T bitsToFloat(uint32_t bits) {
    T f;
    static_assert(sizeof(T) == 4, "");
    __builtin_memcpy(&f, &bits, 4);
    return f;
}

inline uint32_t floatToBits(float f) {
    uint32_t b;
    __builtin_memcpy(&b, &f, 4);
    return b;
}

// The tags for a pointer whose pointee is copied rather than pointed at. The
// letter says how many elements and the case says which way they travel:
//
//   'm' 'M'   one element
//   'a' 'A'   as many as the argument immediately after it says
//   'b' 'B'   as many as the argument immediately before it says
//
// Lower case is a pointer to const, copied in and never back. Upper case is a
// pointer the callee may write through, copied in and copied back.
constexpr bool mirrored(char tag) {
    return tag == 'm' || tag == 'M' || tag == 'a' || tag == 'A' || tag == 'b' ||
           tag == 'B';
}
constexpr bool mirrorWrites(char tag) { return tag == 'M' || tag == 'A' || tag == 'B'; }

}  // namespace detail

// One argument, read in the guest's terms and produced in the host's.
//
// `tag` is the generator's statement of the guest side; `T` is the SDK's of
// the host side. Every combination that is not one of the pairs below is a
// compile error rather than a conversion, which is what makes an SDK change
// under this file break the build instead of the guest.
template <char tag, class T>
T argIn(Frame& f) {
    using detail::never;
    if constexpr (tag == 'p' || tag == 'h' || tag == 'N' || tag == 'o') {
        static_assert(std::is_pointer<T>::value, "'p'/'h'/'N'/'o' want a pointer here");
        using P = typename std::remove_pointer<T>::type;
        const uint32_t g = f.next();
        if constexpr (tag == 'p') {
            // Null stays null. memory.host(0) is a perfectly good host address --
            // the guest's own null page -- so a callee that checks its
            // argument against NULL would be told it had one.
            static_assert(detail::addressable<P>(),
                          "this pointee is not laid out the same in the guest; "
                          "it has to be copied, and the generator must refuse it");
            return g ? reinterpret_cast<T>(f.memory().host(g)) : nullptr;
        } else {
            static_assert(detail::tokenised<P>(),
                          "'h'/'N'/'o' want a pointer to an incomplete type; a "
                          "complete one is memory the guest owns, not a token");
            // tokenFor and not objectFor: see Frame::refuse. objectFor answers
            // any mapped guest address with the window base plus it, which is
            // right for an object and wrong for a token -- a CFStringRef, a
            // SecKeyRef, an AudioFileID -- because the guest can only have one
            // of those if this side handed it over.
            // 'N' is the same thing the SDK says is never null. A guest
            // that has nil here has already lost -- see tag_for in
            // generate_bridges.py -- and the framework faults on it.
            //
            // And a null in the *first* position is refused too, where the
            // SDK does not say it may be one ('o'), because most of
            // CoreFoundation says nothing: CFData.h
            // has no CF_ASSUME_NONNULL_BEGIN in it at all, so CFDataGetLength
            // is generated nullable and CFDataGetLength(NULL) reaches
            // __CF_IS_OBJC, dereferences zero, and takes the launcher down with
            // the app. That is the fault this whole refusal exists to prevent
            // -- the comment on refuse() describes the same shape reached by a
            // different route -- and it was measured on a guest: the
            // host was simply gone from the screen, with an .ips naming
            // CFDataGetLength and nothing in the guest's own log.
            //
            // The first position and not every position, because a null
            // elsewhere in CoreFoundation is routinely meaningful: a base URL,
            // a set of format options, a callbacks struct. It is the object the
            // function is *about* that gets dereferenced, and that is argument
            // one.
            //
            // Where the header does say it, it is so, and the null means
            // something: CGColorSpaceCreatePattern(NULL) is the colour space
            // of a pattern that brings its own colours, which was refused, and
            // a guest that filled its page with a picture's pattern had a black
            // one. Every such function was called with a null, and the one it
            // stopped is left out (NULL_STOPS_IT in generate_bridges.py).
            //
            // An allocator is the exception in that position and the reason
            // this is a type test rather than an index test alone. A null
            // CFAllocatorRef means kCFAllocatorDefault, which is idiomatic in
            // every CF creation function there is -- CFDataCreate(NULL, ...) --
            // and refusing it would break all of them.
            //
            // And a random source, for the same reason: kSecRandomDefault is
            // the only value SecRandom.h has ever had, and it is NULL. The
            // guest is handed that zero for it (see bindClasses) and passes it
            // straight back to SecRandomCopyBytes, which a guest can do before
            // it loads its configuration -- refused, the bytes it wants are
            // never written and the configuration does not load.
            if (!g) {
                constexpr bool allocator =
                    std::is_same<typename std::remove_cv<P>::type,
                                 __CFAllocator>::value;
                constexpr bool random_source =
                    std::is_same<typename std::remove_cv<P>::type, __SecRandom>::value;
                if constexpr (tag == 'N' || detail::neverNull<P>()) {
                    f.refuse(0);
                } else if constexpr (tag != 'o' && !allocator && !random_source) {
                    if (f.taken() == 1) f.refuse(0);
                }
                return nullptr;
            }
            bool an_object = false;
            void* p = f.objc().tokenFor(g, &an_object);
            if (!p) {
                f.refuse(g);
                return nullptr;
            }
            // And of the right kind, where CoreFoundation says what that is.
            //
            // Only for a value that came out of the handle table, which is
            // where an Objective-C or CoreFoundation object goes and where a
            // real one of these would be: CFGetTypeID is a message send to
            // anything that is not a CF object, and the one shape that is
            // neither -- an opaque token some bridge minted, an AudioFileID --
            // is a plain C pointer nothing may ask.
            if (const unsigned long want = detail::TokenKind<P>::want()) {
                if (an_object && f.objc().tokenKindDiffers(p, want)) {
                    f.refuseKind(g, p);
                    return nullptr;
                }
            }
            // IOS32_TOKENWATCH=<substring>. What a token argument resolved to,
            // by the word the guest gave and the class this side found for it.
            //
            // The refusals above are about words that are not tokens. A word
            // that *is* one can still be the wrong one -- a handle for
            // something that is not a SecKey is an address Security will
            // dereference as a key -- and nothing in the log says so, because
            // resolving is the ordinary case and says nothing when it works.
            f.watchToken(g, p);
            if (an_object) p = const_cast<void*>(f.objectsIfPlain(p));
            // An empty array of policies is no policies: see
            // Frame::emptyPolicies. Asked only of an argument the SDK types
            // as any CoreFoundation object, which is what that one is.
            if constexpr ((tag == 'h' || tag == 'o') && std::is_void<typename std::remove_cv<P>::type>::value) {
                if (an_object && f.emptyPolicies(p)) return nullptr;
            }
            // A context a view's -drawRect: was handed and the guest kept is
            // its view's store from its first use after that -drawRect:
            // returned. See CgBridge::keptContext.
            if constexpr (std::is_same<typename std::remove_cv<P>::type, CGContext>::value) {
                p = f.objc().cg().keptContext(p, f.objc());
            }
            return reinterpret_cast<T>(p);
        }
    } else if constexpr (tag == 'H') {
        static_assert(std::is_pointer<T>::value, "'H' wants a pointer here");
        using P = typename std::remove_pointer<T>::type;
        static_assert(std::is_pointer<P>::value, "'H' is a pointer to a pointer");
        static_assert(detail::tokenised<typename std::remove_pointer<P>::type>(),
                      "'H' wants a slot holding a token; a pointer to something "
                      "this side knows the size of is memory, and how much of it "
                      "is not in the signature");
        // A null slot is not a slot. Passing one of these NULL is how a caller
        // says it does not want the second answer -- CFStreamCreateBoundPair
        // takes two and either may be omitted -- and memory.host(0) would hand
        // the callee a perfectly writable page instead.
        const uint32_t g = f.next();
        // Through `void*`, because the slot is a word of storage and the type
        // the callee writes through it is the SDK's. A direct cast from
        // `void**` to `CFStringRef*` is the one the compiler reads as casting
        // constness away -- the const is on the pointee of the pointee.
        return g ? static_cast<T>(static_cast<void*>(f.slot(g))) : nullptr;
    } else if constexpr (detail::mirrored(tag)) {
        static_assert(std::is_pointer<T>::value, "a mirrored argument is a pointer");
        // Only the address. The copy is made by detail::mirrorArgs once every
        // argument is off the word stream, because a run's length may be an
        // argument that has not been read yet.
        f.deferMirror(f.next());
        return nullptr;
    } else if constexpr (tag == 'k' || tag == 'K') {
        // A callback: 'k' a function pointer, 'K' a block. The guest's word
        // is guest code, or a literal that leads to some, and is nothing this
        // host can branch to -- so the callee is handed a thunk in its place,
        // by invokeCb, which is the only caller that knows the callback's own
        // shape. Plain invoke() does not, and refuses to be given one.
        f.deferCallback(f.next());
        return nullptr;
    } else if constexpr (tag == 'w') {
        using S = detail::StorageT<T>;
        static_assert(std::is_integral<S>::value, "'w' wants an integer or an enum");
        static_assert(sizeof(S) <= 4, "'w' is one guest word into a type of the same width");
        if constexpr (std::is_same<S, bool>::value) {
            // A guest BOOL is one byte in a four-byte slot, and the three
            // above it are whatever the caller last had there.
            return static_cast<T>((f.next() & 0xFFu) != 0);
        } else {
            return static_cast<T>(static_cast<S>(f.next()));
        }
    } else if constexpr (tag == 'n') {
        using S = detail::StorageT<T>;
        static_assert(std::is_integral<S>::value, "'n' wants an integer or an enum");
        static_assert(sizeof(S) == 8, "'n' is the guest's four bytes into the host's eight");
        if constexpr (std::is_signed<S>::value) {
            return static_cast<T>(static_cast<S>(static_cast<int32_t>(f.next())));
        } else {
            return static_cast<T>(static_cast<S>(f.next()));
        }
    } else if constexpr (tag == 'q') {
        using S = detail::StorageT<T>;
        // `long double` lands here as well as `double`, and on this ABI they
        // are the same eight bytes: Apple's ARM64 makes a long double a
        // double, exactly as armv7 does. The sizeof is what says so -- on a
        // target where it is sixteen this stops the build rather than reading
        // half of one.
        if constexpr (std::is_floating_point<S>::value) {
            static_assert(sizeof(S) == 8, "'q' is two guest words");
            uint64_t bits = f.next64();
            S d;
            __builtin_memcpy(&d, &bits, 8);
            return d;
        } else {
            static_assert(std::is_integral<S>::value, "'q' wants a 64-bit integer or a double");
            static_assert(sizeof(S) == 8, "'q' is two guest words");
            return static_cast<T>(static_cast<S>(f.next64()));
        }
    } else if constexpr (tag == 'f') {
        static_assert(std::is_same<T, float>::value, "'f' is a single, and stays one");
        return detail::bitsToFloat<float>(f.next());
    } else if constexpr (tag == 'c') {
        static_assert(std::is_same<T, double>::value,
                      "'c' is a CGFloat: one guest word widened to the host's double");
        return static_cast<double>(detail::bitsToFloat<float>(f.next()));
    } else if constexpr (tag == 's') {
        static_assert(std::is_class<T>::value || std::is_union<T>::value,
                      "'s' wants a struct or a union passed by value");
        return ByValue<T>::read(f);
    } else if constexpr (tag == 'V') {
        // A sixteen-byte vector by value. This host passes one in a vector
        // register; the guest does not. Apple's armv7 convention keeps every
        // argument in the core registers and on the stack -- floating point
        // too, see Frame -- and a vector is no exception: it arrives as its
        // sixteen bytes in four consecutive words, wherever the word stream
        // happens to stand, with nothing skipped to align it. In guest code
        // that is the `vmov r0, r1, d16` / `vmov r2, r3, d17` ahead of a call
        // to vsinf, and a second vector stored whole at the stack pointer.
        static_assert(detail::SameBytes<T>::value && sizeof(T) == 16,
                      "'V' wants one of the sixteen-byte vectors whose "
                      "elements are the same bytes in the guest");
        uint32_t words[4];
        for (uint32_t& w : words) w = f.next();
        T v;
        __builtin_memcpy(&v, words, 16);
        return v;
    } else {
        static_assert(never<T>, "unknown argument tag");
    }
}

// The answer, put where the guest looks for it. See the return conventions in
// libc_bridge.mm: everything comes back in r0, or in r0 and r1 for eight
// bytes, floating point included.
template <char tag, class T>
void retOut(Frame& f, T v) {
    using detail::never;
    if constexpr (tag == 'h') {
        static_assert(std::is_pointer<T>::value, "'h' wants a pointer here");
        // handleFor takes a reference of its own, so what comes back stays
        // alive for as long as the guest can name it. It also leaks, which is
        // true of every other native object the guest is handed; see the
        // handle table in objc_bridge.mm.
        f.ret(v ? f.objc().handleFor(const_cast<void*>(
                      reinterpret_cast<const void*>(v)))
                : 0);
    } else if constexpr (tag == 'w' || tag == 'n') {
        using S = detail::StorageT<T>;
        static_assert(std::is_integral<S>::value, "'w'/'n' want an integer or an enum");
        // 'n' is the host's eight bytes back into the guest's four. Narrowing
        // rather than refusing: this is what the guest's own `long` is, and a
        // count or an index that does not fit in it did not fit in the guest's
        // variable either.
        f.ret(static_cast<uint32_t>(static_cast<S>(v)));
    } else if constexpr (tag == 'q') {
        using S = detail::StorageT<T>;
        if constexpr (std::is_floating_point<S>::value) {
            static_assert(sizeof(S) == 8, "'q' is two guest words");
            // A long double is a double here too, so the bits are the
            // double's. Answered as the device left it: see Frame::answer.
            double d;
            __builtin_memcpy(&d, &v, 8);
            d = f.answer(d);
            uint64_t bits;
            __builtin_memcpy(&bits, &d, 8);
            f.ret64(bits);
        } else {
            static_assert(std::is_integral<S>::value, "'q' wants a 64-bit integer or a double");
            static_assert(sizeof(S) == 8, "'q' is two guest words");
            f.ret64(static_cast<uint64_t>(static_cast<S>(v)));
        }
    } else if constexpr (tag == 'f') {
        static_assert(std::is_same<T, float>::value, "'f' is a single, and stays one");
        f.ret(detail::floatToBits(f.answer(v)));
    } else if constexpr (tag == 'c') {
        static_assert(std::is_same<T, double>::value, "'c' is a CGFloat");
        // Narrowed first: a double that is no denormal can be a float that
        // is, and the device's CGFloat was the float.
        f.ret(detail::floatToBits(f.answer(static_cast<float>(v))));
    } else if constexpr (tag == 'V') {
        // A vector answer is the one answer wider than r0 and r1: sixteen
        // bytes come back in r0 to r3, lowest word first, and not through a
        // buffer of the caller's as a struct of that size would. Guest code
        // reads it back with `vmov d16, r0, r1` / `vmov d17, r2, r3`.
        static_assert(detail::SameBytes<T>::value && sizeof(T) == 16,
                      "'V' wants one of the sixteen-byte vectors whose "
                      "elements are the same bytes in the guest");
        uint32_t words[4];
        __builtin_memcpy(words, &v, 16);
        f.ret128(words);
    } else if constexpr (tag == 'p') {
        static_assert(never<T>,
                      "a host address cannot be handed to the guest: it does not "
                      "fit in a word and means nothing over there");
    } else {
        static_assert(never<T>, "unknown return tag");
    }
}

// ------------------------------------------------------ structs passed by value
//
// A struct argument is not a pointer on either side: it is its fields, laid
// out one after another. On armv7 that is a run of words in the same argument
// list everything else comes out of, which is why reading one needs no new
// machinery -- each field is read by the tag it would have had on its own.
//
// What it does need is the shape, and the shape is the one thing neither side
// can supply. The host type knows its own fields but not their guest widths
// (a CGRect is four doubles here and four floats there); the guest's
// declaration knows the widths but is not the type being called. So the shapes
// are written out here, once, and the generator checks each one against the
// guest's own declaration of that struct before it emits anything -- a field
// that has moved or changed width stops the build rather than shifting every
// argument after it.
//
// Eight shapes and a few relatives cover nearly the whole tier. That is the
// point: two hundred functions were blocked by ten structs, not by two hundred
// problems.
namespace detail {

// Where a struct answer goes. A struct wider than a word does not come back in
// registers at all: the caller allocates room for it and passes that address
// ahead of every declared argument, and what the call answers with is the same
// address. The span is checked once, because bridge code runs with the guest
// fault handler disarmed and a dropped write is survivable in a way a fault is
// not.
class Writer {
public:
    Writer(Frame& f, uint32_t at) : f_(f), at_(at), end_(at ? f.memory().regionEnd(at) : 0) {}

    // A float field is answered as retOut answers a float: see Frame::answer.
    template <char tag, class T>
    void put(T v) {
        if constexpr (tag == 'q') {
            uint64_t bits;
            if constexpr (std::is_floating_point<detail::StorageT<T>>::value) {
                static_assert(sizeof(detail::StorageT<T>) == 8, "'q' is two words");
                double d;
                __builtin_memcpy(&d, &v, 8);
                d = f_.answer(d);
                __builtin_memcpy(&bits, &d, 8);
            } else {
                bits = static_cast<uint64_t>(static_cast<detail::StorageT<T>>(v));
            }
            word(static_cast<uint32_t>(bits));
            word(static_cast<uint32_t>(bits >> 32));
        } else if constexpr (tag == 'c') {
            word(floatToBits(f_.answer(static_cast<float>(v))));
        } else if constexpr (tag == 'f') {
            word(floatToBits(f_.answer(v)));
        } else {
            static_assert(tag == 'w' || tag == 'n', "unknown field tag");
            word(static_cast<uint32_t>(static_cast<detail::StorageT<T>>(v)));
        }
    }

    // A struct as the guest lays it out, already built: exactly its own
    // bytes, which for a struct of six is six and not two words -- the two
    // after it in the caller's buffer are the caller's.
    void bytes(const void* image, uint32_t n) {
        if (at_ && end_ >= static_cast<uint64_t>(at_) + off_ + n) {
            __builtin_memcpy(f_.memory().host(at_ + off_), image, n);
        }
        off_ += n;
    }

    uint32_t base() const { return at_; }
    Frame& frame() { return f_; }

private:
    void word(uint32_t w) {
        if (at_ && end_ >= static_cast<uint64_t>(at_) + off_ + 4) {
            f_.memory().write<uint32_t>(at_ + off_, w);
        }
        off_ += 4;
    }
    Frame& f_;
    uint32_t at_, off_ = 0;
    uint64_t end_;
};

}  // namespace detail

// The shapes. Each reads its fields in declaration order out of the guest's
// word stream, and writes them back the same way.
#define IOS32_GEN_SHAPE_2(T, t0, m0, t1, m1)                            \
    template <> struct ByValue<T> {                                     \
        static T read(Frame& f) {                                       \
            T v;                                                        \
            v.m0 = argIn<t0, decltype(v.m0)>(f);                        \
            v.m1 = argIn<t1, decltype(v.m1)>(f);                        \
            return v;                                                   \
        }                                                               \
        static void write(detail::Writer& w, const T& v) {              \
            w.put<t0>(v.m0);                                            \
            w.put<t1>(v.m1);                                            \
        }                                                               \
    }
#define IOS32_GEN_SHAPE_4(T, t0, m0, t1, m1, t2, m2, t3, m3)            \
    template <> struct ByValue<T> {                                     \
        static T read(Frame& f) {                                       \
            T v;                                                        \
            v.m0 = argIn<t0, decltype(v.m0)>(f);                        \
            v.m1 = argIn<t1, decltype(v.m1)>(f);                        \
            v.m2 = argIn<t2, decltype(v.m2)>(f);                        \
            v.m3 = argIn<t3, decltype(v.m3)>(f);                        \
            return v;                                                   \
        }                                                               \
        static void write(detail::Writer& w, const T& v) {              \
            w.put<t0>(v.m0);                                            \
            w.put<t1>(v.m1);                                            \
            w.put<t2>(v.m2);                                            \
            w.put<t3>(v.m3);                                            \
        }                                                               \
    }

IOS32_GEN_SHAPE_2(CGPoint, 'c', x, 'c', y);
IOS32_GEN_SHAPE_2(CGSize, 'c', width, 'c', height);
IOS32_GEN_SHAPE_2(CGVector, 'c', dx, 'c', dy);
IOS32_GEN_SHAPE_2(CFRange, 'n', location, 'n', length);
#ifdef __OBJC__
IOS32_GEN_SHAPE_2(NSRange, 'n', location, 'n', length);
#endif
// CMTime's fields are already the same width on both sides -- an int64, two
// 32-bit words, another int64 -- and iOS aligns a 64-bit type to four, so the
// offsets match as well. It is here because it is still *passed* differently:
// six words in the guest's argument list against three registers here.
IOS32_GEN_SHAPE_4(CMTime, 'q', value, 'w', timescale, 'w', flags, 'q', epoch);

template <>
struct ByValue<CGRect> {
    static CGRect read(Frame& f) {
        CGRect v;
        v.origin = ByValue<CGPoint>::read(f);
        v.size = ByValue<CGSize>::read(f);
        return v;
    }
    static void write(detail::Writer& w, const CGRect& v) {
        ByValue<CGPoint>::write(w, v.origin);
        ByValue<CGSize>::write(w, v.size);
    }
};

template <>
struct ByValue<CMTimeRange> {
    static CMTimeRange read(Frame& f) {
        CMTimeRange v;
        v.start = ByValue<CMTime>::read(f);
        v.duration = ByValue<CMTime>::read(f);
        return v;
    }
    static void write(detail::Writer& w, const CMTimeRange& v) {
        ByValue<CMTime>::write(w, v.start);
        ByValue<CMTime>::write(w, v.duration);
    }
};

template <>
struct ByValue<CGAffineTransform> {
    static CGAffineTransform read(Frame& f) {
        CGAffineTransform v;
        v.a = argIn<'c', CGFloat>(f);
        v.b = argIn<'c', CGFloat>(f);
        v.c = argIn<'c', CGFloat>(f);
        v.d = argIn<'c', CGFloat>(f);
        v.tx = argIn<'c', CGFloat>(f);
        v.ty = argIn<'c', CGFloat>(f);
        return v;
    }
    static void write(detail::Writer& w, const CGAffineTransform& v) {
        w.put<'c'>(v.a);
        w.put<'c'>(v.b);
        w.put<'c'>(v.c);
        w.put<'c'>(v.d);
        w.put<'c'>(v.tx);
        w.put<'c'>(v.ty);
    }
};

#if TARGET_OS_IPHONE && defined(__OBJC__)
IOS32_GEN_SHAPE_2(UIOffset, 'c', horizontal, 'c', vertical);
IOS32_GEN_SHAPE_4(UIEdgeInsets, 'c', top, 'c', left, 'c', bottom, 'c', right);
#endif

#undef IOS32_GEN_SHAPE_2
#undef IOS32_GEN_SHAPE_4

// ------------------------------------------- pointees that have to be copied
//
// A pointer argument is normally the guest's own address, and the callee reads
// the guest's bytes where they lie. That is only sound where both sides agree
// what the bytes are. A `vImage_Buffer *` is a pointer and three counts --
// sixteen bytes over there, thirty-two here -- and a `CFIndex *` is four bytes
// against eight; the callee cannot be pointed at either.
//
// So it is pointed at a copy. Before the call a host temporary is filled from
// the guest's bytes, field by field; the callee is handed the temporary; and
// if the pointer is to non-const, what the callee left there is written back
// into the guest's layout afterwards. A null stays null.
//
// Mirror<T> is what knows the fields. Like ByValue it is a statement about
// both sides at once and so cannot be worked out here: the generated file
// writes one per struct, from clang's record layout for the guest and from the
// member names for this host --
//
//     template <> struct Mirror<vImage_Buffer> {
//         static constexpr uint32_t kGuestSize = 16;
//         static constexpr bool kWritable = false;
//         template <class V> static void each(V& io, uint32_t g, vImage_Buffer& v) {
//             io.addr(g + 0, v.data);
//             io.template conv<4>(g + 4, v.height);
//             ...
//
// -- where every offset and every size written down is the guest's, and every
// type is whatever this compiler says the member is. `each` is run once with a
// visitor that reads the guest and once, for a writable pointer, with one that
// writes it; the same list of fields serves both, so the two directions cannot
// come to disagree about where a field is.
//
// What a field can be:
//
//   same   bytes that mean the same thing on both sides -- a UInt32, a double,
//          a nested struct both lay out alike, an array of any of them
//   conv   a scalar of a different width, a nested struct that has a Mirror of
//          its own, or an array of either
//   addr   a pointer to guest memory: the guest's address in, as this host's.
//          Never out. A callee that stores a pointer of its own there has
//          stored a host address, and no guest word can hold one -- so a
//          struct with such a field is copied in only, kWritable says so, and
//          the generator refuses it behind a pointer to non-const
//   token  a CF or Objective-C object: a handle over there, an address here
//
// One element unless the tag says otherwise -- see detail::mirrored for the
// tags and tools/generate_bridges.py for what decides between them.

// The scalars. `long` and `unsigned long` and anything stored as one: four
// bytes in the guest, eight here, widened by sign or by zero as the host type
// says, and narrowed on the way back the way retOut narrows an 'n'.
template <class T>
struct Mirror<T, std::enable_if_t<
                     std::is_same<detail::StorageT<T>, long>::value ||
                     std::is_same<detail::StorageT<T>, unsigned long>::value>> {
    static constexpr uint32_t kGuestSize = 4;
    static constexpr bool kWritable = true;
    template <class V> static void each(V& io, uint32_t g, T& v) { io.word(g, v); }
};
// A CGFloat, and only a CGFloat: a single over there and a double here. A
// pointer to something that is a `double` on both sides is the same eight
// bytes and never gets here -- the generator tags it 'p'.
template <>
struct Mirror<double> {
    static constexpr uint32_t kGuestSize = 4;
    static constexpr bool kWritable = true;
    template <class V> static void each(V& io, uint32_t g, double& v) { io.real(g, v); }
};

namespace detail {

// How many guest bytes a member occupies, from the Mirrors of what it is made
// of. An array is its elements end to end, in both layouts.
template <class M> struct GuestSize {
    static constexpr uint32_t value = Mirror<std::remove_cv_t<M>>::kGuestSize;
};
template <class E, size_t N> struct GuestSize<E[N]> {
    static constexpr uint32_t value = N * GuestSize<E>::value;
};

template <class V, class M>
void mirrorEach(V& io, uint32_t at, M& m) {
    if constexpr (std::is_array<M>::value) {
        using E = std::remove_extent_t<M>;
        for (size_t i = 0; i < std::extent<M>::value; ++i) {
            mirrorEach(io, at + static_cast<uint32_t>(i) * GuestSize<E>::value, m[i]);
        }
    } else {
        using Q = std::remove_cv_t<M>;
        Mirror<Q>::each(io, at, const_cast<Q&>(m));
    }
}

// Guest to host. The span being read was bounded once by mirrorIn, so nothing
// here asks again.
struct MirrorIn {
    Frame& f;
    // Whether a token field that is not a token refuses the call. It does
    // behind a pointer to const, where the callee is going to read it. Behind
    // a pointer the callee writes through it cannot: an out-parameter arrives
    // holding whatever the guest's stack last held, and that must read as
    // nothing rather than stop a call that never looks at it.
    bool strict;

    template <uint32_t Size, class M> void same(uint32_t at, M& m) {
        static_assert(sizeof(M) == Size,
                      "this member is not the size the generator read for the guest");
        __builtin_memcpy(const_cast<void*>(static_cast<const void*>(&m)),
                         f.memory().host(at), Size);
    }
    template <uint32_t Size, class M> void conv(uint32_t at, M& m) {
        static_assert(GuestSize<M>::value == Size,
                      "this member is not the size the generator read for the guest");
        mirrorEach(*this, at, m);
    }
    template <class M> void word(uint32_t at, M& m) {
        using S = StorageT<M>;
        const uint32_t w = f.memory().template read<uint32_t>(at);
        if constexpr (std::is_signed<S>::value) {
            m = static_cast<M>(static_cast<S>(static_cast<int32_t>(w)));
        } else {
            m = static_cast<M>(static_cast<S>(w));
        }
    }
    void real(uint32_t at, double& m) {
        m = static_cast<double>(bitsToFloat<float>(f.memory().template read<uint32_t>(at)));
    }
    template <class M> void addr(uint32_t at, M& m) {
        static_assert(std::is_pointer<M>::value, "addr is a pointer field");
        static_assert(addressable<std::remove_pointer_t<M>>(),
                      "what this field points at is not laid out the same in "
                      "the guest, and the generator must refuse the struct");
        const uint32_t g = f.memory().template read<uint32_t>(at);
        // Null stays null, for the reason it does in argIn's 'p'.
        m = g ? reinterpret_cast<M>(f.memory().host(g)) : nullptr;
    }
    template <class M> void token(uint32_t at, M& m) {
        static_assert(std::is_pointer<M>::value, "token is a pointer field");
        const uint32_t g = f.memory().template read<uint32_t>(at);
        void* p = g ? f.objc().tokenFor(g) : nullptr;
        if (g && !p && strict) f.refuse(g);
        m = reinterpret_cast<M>(p);
    }
};

// Host to guest. Bounded by mirrorIn like the reads, and only ever run over a
// struct with no addr field.
struct MirrorOut {
    Frame& f;

    template <uint32_t Size, class M> void same(uint32_t at, M& m) {
        __builtin_memcpy(f.memory().host(at), &m, Size);
    }
    template <uint32_t Size, class M> void conv(uint32_t at, M& m) {
        mirrorEach(*this, at, m);
    }
    template <class M> void word(uint32_t at, M& m) {
        // The host's eight bytes back into the guest's four, as retOut's 'n'.
        f.memory().template write<uint32_t>(at, static_cast<uint32_t>(static_cast<StorageT<M>>(m)));
    }
    void real(uint32_t at, double& m) {
        f.memory().template write<uint32_t>(at, floatToBits(static_cast<float>(m)));
    }
    template <class M> void addr(uint32_t, M&) {
        static_assert(never<M>,
                      "a pointer field cannot be written back: what the callee "
                      "left in it may be a host address, which no guest word "
                      "holds. The generator must refuse this struct behind a "
                      "pointer to non-const");
    }
    template <class M> void token(uint32_t at, M& m) {
        // Left alone where the callee left it alone. handleFor answers the
        // same handle for the same object, but a field the guest never
        // initialised holds a word that is no handle at all, and that word is
        // the guest's to keep.
        const uint32_t cur = f.memory().template read<uint32_t>(at);
        void* p = const_cast<void*>(reinterpret_cast<const void*>(m));
        if ((cur ? f.objc().tokenFor(cur) : nullptr) == p) return;
        f.memory().template write<uint32_t>(at, p ? f.objc().handleFor(p) : 0);
    }
};

// ---- a struct by value, as its image
//
// The shapes further up read a struct one field to a word, which is all a
// struct made of whole words needs. The general case is the same thing looked
// at from the other end: what the guest puts in its argument list is the
// struct's memory image, cut into words -- r0 to r3 and then the stack, in
// order, split between the last register and the stack if that is where it
// falls, with a short tail rounded up to a word and nothing skipped for
// alignment (iOS aligns an argument to four whatever the type asks for; a
// GLKMatrix4 declared aligned to sixteen starts in r1 if a token took r0). So
// the words are taken off the stream into a buffer, and the buffer is the
// guest's struct. Converting that into this host's struct is exactly what a
// Mirror does for a pointee, and the same Mirror does it -- visited by a pair
// that reads and writes the buffer instead of guest memory.
//
// A pointer field is read as a guest address, as it is behind a pointer to
// const: the callee has a copy and nothing it stores there comes back. On the
// way out there is no such reading, so a struct with one is not returned --
// ImageOut says so at compile time and the generator refuses it first.
struct ImageIn {
    Frame& f;
    const uint8_t* image;

    uint32_t wordAt(uint32_t at) const {
        uint32_t w;
        __builtin_memcpy(&w, image + at, 4);
        return w;
    }
    template <uint32_t Size, class M> void same(uint32_t at, M& m) {
        static_assert(sizeof(M) == Size,
                      "this member is not the size the generator read for the guest");
        __builtin_memcpy(const_cast<void*>(static_cast<const void*>(&m)), image + at, Size);
    }
    template <uint32_t Size, class M> void conv(uint32_t at, M& m) {
        static_assert(GuestSize<M>::value == Size,
                      "this member is not the size the generator read for the guest");
        mirrorEach(*this, at, m);
    }
    template <class M> void word(uint32_t at, M& m) {
        using S = StorageT<M>;
        if constexpr (std::is_signed<S>::value) {
            m = static_cast<M>(static_cast<S>(static_cast<int32_t>(wordAt(at))));
        } else {
            m = static_cast<M>(static_cast<S>(wordAt(at)));
        }
    }
    void real(uint32_t at, double& m) {
        m = static_cast<double>(bitsToFloat<float>(wordAt(at)));
    }
    template <class M> void addr(uint32_t at, M& m) {
        static_assert(std::is_pointer<M>::value, "addr is a pointer field");
        static_assert(addressable<std::remove_pointer_t<M>>(),
                      "what this field points at is not laid out the same in "
                      "the guest, and the generator must refuse the struct");
        const uint32_t g = wordAt(at);
        m = g ? reinterpret_cast<M>(f.memory().host(g)) : nullptr;
    }
    template <class M> void token(uint32_t at, M& m) {
        static_assert(std::is_pointer<M>::value, "token is a pointer field");
        // An argument the callee is going to read, so a word that is not a
        // token refuses the call, as it does behind a pointer to const.
        const uint32_t g = wordAt(at);
        void* p = g ? f.objc().tokenFor(g) : nullptr;
        if (g && !p) f.refuse(g);
        m = reinterpret_cast<M>(p);
    }
};

struct ImageOut {
    Frame& f;
    uint8_t* image;

    void wordTo(uint32_t at, uint32_t w) { __builtin_memcpy(image + at, &w, 4); }
    template <uint32_t Size, class M> void same(uint32_t at, M& m) {
        static_assert(sizeof(M) == Size,
                      "this member is not the size the generator read for the guest");
        __builtin_memcpy(image + at, &m, Size);
    }
    template <uint32_t Size, class M> void conv(uint32_t at, M& m) {
        mirrorEach(*this, at, m);
    }
    template <class M> void word(uint32_t at, M& m) {
        wordTo(at, static_cast<uint32_t>(static_cast<StorageT<M>>(m)));
    }
    void real(uint32_t at, double& m) { wordTo(at, floatToBits(static_cast<float>(m))); }
    template <class M> void addr(uint32_t, M&) {
        static_assert(never<M>,
                      "a pointer field in a struct handed back is a host "
                      "address, which no guest word holds. The generator must "
                      "refuse this struct as a return");
    }
    template <class M> void token(uint32_t at, M& m) {
        // A handle, as a token answered on its own would be.
        void* p = const_cast<void*>(reinterpret_cast<const void*>(m));
        wordTo(at, p ? f.objc().handleFor(p) : 0);
    }
};

// What the generated file derives a ByValue from where the struct is not a
// run of whole words: `template <> struct ByValue<T> : detail::ByImage<T> {};`
// beside the Mirror<T> that says where the fields are. The description is a
// parameter only so that m32run --gen can hand in one of its own and read a
// struct no SDK function takes; everything generated uses Mirror<T>.
template <class T, class M = Mirror<T>>
struct ByImage {
    static constexpr uint32_t kSize = M::kGuestSize;
    static constexpr uint32_t kWords = (kSize + 3) / 4;

    static T read(Frame& f) {
        // As many words as the image covers. The last may be part image and
        // part nothing: the guest loads a six-byte struct as a word and a
        // half-word, and what is in the other half is not looked at.
        uint32_t words[kWords];
        for (uint32_t i = 0; i < kWords; ++i) words[i] = f.next();
        // Zeroed whole, padding included: this host's layout has bytes the
        // guest's has not, and they are not the stack's to supply.
        T v;
        __builtin_memset(static_cast<void*>(&v), 0, sizeof(T));
        ImageIn in{f, reinterpret_cast<const uint8_t*>(words)};
        M::each(in, 0, v);
        return v;
    }
    static void write(Writer& w, const T& v) {
        uint32_t words[kWords] = {};
        ImageOut out{w.frame(), reinterpret_cast<uint8_t*>(words)};
        M::each(out, 0, const_cast<T&>(v));
        w.bytes(words, kSize);
    }
};

// The longest run a count can ask for. Not a property of any function: it is
// what separates a count from a word that was never one, before a size is
// computed from it.
constexpr uint64_t kLongestRun = 1u << 24;

// A count as the caller gave it. A negative one is no elements.
template <class N>
uint64_t runLength(N n) {
    using S = StorageT<N>;
    const S v = static_cast<S>(n);
    if constexpr (std::is_signed<S>::value) {
        return v < 0 ? 0 : static_cast<uint64_t>(v);
    } else {
        return static_cast<uint64_t>(v);
    }
}

// The host copy of mirror `k`, `n` elements long, or null for a null pointer.
template <class P, bool writes>
P* mirrorIn(Frame& f, unsigned k, uint64_t n) {
    static_assert(alignof(P) <= 16, "calloc aligns to sixteen");
    Frame::MirrorRec& r = f.mirrorRec(k);
    if (!r.guest) return nullptr;
    const uint64_t span = n * Mirror<P>::kGuestSize;
    // Bounded before anything is read: bridge code runs with the guest's fault
    // handler disarmed. And writable for a copy that will be written back,
    // because mapped is not enough -- see GuestMemory::isWritable.
    if (n > kLongestRun ||
        (n && (f.memory().regionEnd(r.guest) < static_cast<uint64_t>(r.guest) + span ||
               (writes && !f.memory().isWritable(r.guest))))) {
        f.refuseRun(r.arg, r.guest, span);
        return nullptr;
    }
    // Zeroed, so that padding this host has and the guest does not is nothing
    // rather than whatever the heap last held. One element at least: a run of
    // none is still a pointer that is not null.
    P* host = static_cast<P*>(calloc(n ? n : 1, sizeof(P)));
    if (!host) {
        f.refuseRun(r.arg, r.guest, span);
        return nullptr;
    }
    MirrorIn in{f, !writes};
    for (uint64_t i = 0; i < n; ++i) {
        Mirror<P>::each(in, r.guest + static_cast<uint32_t>(i) * Mirror<P>::kGuestSize,
                        host[i]);
    }
    r.host = host;
    r.count = static_cast<uint32_t>(n);
    // Only instantiated for a pointer the callee writes through, which is what
    // lets MirrorOut refuse a pointer field at compile time without refusing
    // the struct behind a pointer to const.
    if constexpr (writes) {
        r.out = [](Frame& fr, uint32_t guest, void* h, uint32_t count) {
            // Bounded again before anything is written, for the reason it was
            // bounded before anything was read. A callee that waits ran
            // outside the bridge's section -- see callOutside -- so the
            // guest's map is not known to be what it was when the copy was
            // made.
            const uint64_t span = static_cast<uint64_t>(count) * Mirror<P>::kGuestSize;
            if (count && (fr.memory().regionEnd(guest) < static_cast<uint64_t>(guest) + span ||
                          !fr.memory().isWritable(guest))) {
                return;
            }
            MirrorOut out{fr};
            for (uint32_t i = 0; i < count; ++i) {
                Mirror<P>::each(out, guest + i * Mirror<P>::kGuestSize,
                                static_cast<P*>(h)[i]);
            }
        };
    }
    return host;
}

// The tags of a call, by position.
template <char... A>
struct TagList {
    static constexpr char at(size_t i) {
        const char t[] = {A..., '\0'};
        return t[i];
    }
    static constexpr size_t size = sizeof...(A);
};

// The arguments of one call, each of the type the SDK's declaration gives it.
//
// A std::tuple would do, and did. But the compiler makes one for every
// signature of the table, and with it, and std::apply,
// core/src/bridge/generated_bridges.mm took 64 s and 6.1 GB to compile. It
// takes 26 s and 2.8 GB with this, and a machine of 7 GB does not swap.
template <size_t I, class P> struct ArgumentAt { P value; };
template <class Seq, class... Ps> struct ArgumentsBy;
template <size_t... I, class... Ps>
struct ArgumentsBy<std::index_sequence<I...>, Ps...> : ArgumentAt<I, Ps>... {};
template <class... Ps>
using Arguments = ArgumentsBy<std::index_sequence_for<Ps...>, Ps...>;

template <size_t I, class P> P& get(ArgumentAt<I, P>& a) { return a.value; }
template <size_t I, class P> const P& get(const ArgumentAt<I, P>& a) { return a.value; }
// The type of one of them, for decltype: never defined.
template <size_t I, class P> P typeAt(const ArgumentAt<I, P>&);

// The copies, made once every argument has been read. argIn left a null where
// each mirrored pointer goes and the guest's address in the frame, in order;
// this fills them in, which is the first moment a run's length is known.
template <class Tags, size_t I, class... Ps>
void mirrorArg(Frame& f, Arguments<Ps...>& args, unsigned& k) {
    if constexpr (mirrored(Tags::at(I))) {
        constexpr char tag = Tags::at(I);
        using T = decltype(typeAt<I>(args));
        using Q = std::remove_pointer_t<T>;
        using P = std::remove_cv_t<Q>;
        static_assert(mirrorWrites(tag) == !std::is_const<Q>::value,
                      "the tag and the SDK declaration disagree about whether "
                      "the callee may write through this pointer");
        static_assert(!mirrorWrites(tag) || Mirror<P>::kWritable,
                      "this pointee has a pointer field, which cannot be "
                      "written back");
        uint64_t n = 1;
        if constexpr (tag == 'a' || tag == 'A') {
            static_assert(I + 1 < sizeof...(Ps), "'a' wants a count after the pointer");
            static_assert(Tags::at(I + 1) == 'w' || Tags::at(I + 1) == 'n',
                          "'a' counts by an integer argument");
            n = runLength(get<I + 1>(args));
        } else if constexpr (tag == 'b' || tag == 'B') {
            static_assert(I > 0, "'b' wants a count before the pointer");
            static_assert(Tags::at(I - 1) == 'w' || Tags::at(I - 1) == 'n',
                          "'b' counts by an integer argument");
            n = runLength(get<I - 1>(args));
        }
        // A run the callee only reads, given as null with a count that says
        // it holds something: the same call nullInputAt refuses for a 'p', and
        // refused here for the same reason.
        if constexpr (tag == 'a' || tag == 'b') {
            if (!f.mirrorRec(k).guest && n > 0) f.refuseNullInput(I + 1);
        }
        get<I>(args) = static_cast<T>(mirrorIn<P, mirrorWrites(tag)>(f, k++, n));
    }
}

template <class Tags, class... Ps, size_t... I>
void mirrorArgs(Frame& f, Arguments<Ps...>& args, std::index_sequence<I...>) {
    unsigned k = 0;
    (mirrorArg<Tags, I, Ps...>(f, args, k), ...);
    (void)k;
}

// Whether argument I is a buffer the callee only reads -- a pointer to const,
// tagged 'p' -- given as null, with the count after it saying it holds
// something. Decided by the declaration and the tags alone, so a bridge with no
// such pair compiles to nothing here. A null with a count of zero is the
// ordinary empty buffer, and a null buffer the callee writes into is how a
// caller asks how big it would have to be; neither is touched.
template <class Tags, size_t I, class... Ps>
bool nullInputAt(const Arguments<Ps...>& args) {
    if constexpr (I + 1 < sizeof...(Ps)) {
        if constexpr (Tags::at(I) == 'p' && Tags::at(I + 1) == 'n') {
            using T = decltype(typeAt<I>(args));
            using N = decltype(typeAt<I + 1>(args));
            if constexpr (std::is_pointer<T>::value &&
                          std::is_const<std::remove_pointer_t<T>>::value &&
                          std::is_integral<N>::value) {
                return get<I>(args) == nullptr && get<I + 1>(args) > 0;
            }
        }
    }
    return false;
}

// The first argument for which nullInputAt says so, counted from one, or zero.
template <class Tags, class... Ps, size_t... I>
unsigned nullInputWithLength(const Arguments<Ps...>& args, std::index_sequence<I...>) {
    unsigned at = 0;
    ((at == 0 && nullInputAt<Tags, I, Ps...>(args) ? (at = I + 1) : 0), ...);
    return at;
}

// A call's parameters, to be deduced from.
template <class... Ps> struct Parameters {};

// The arguments of a call, read in declaration order, with the pointees that
// are copied in their places and a null input refused.
//
// The order is the point. C++ does not say which order it evaluates a call's
// arguments in, so expanding the pack straight into `fn(...)` would read the
// guest's word stream in whatever order the compiler felt like -- which on
// this compiler is right to left, and would have silently reversed every
// bridge of more than one argument. A braced initialiser list is the one
// construct that is guaranteed left to right, so the words are taken here and
// the call is made from what holds them afterwards.
template <char... A, class... Ps>
Arguments<Ps...> takeArguments(Frame& f, Parameters<Ps...>) {
    using Tags = TagList<A...>;
    Arguments<Ps...> args{{argIn<A, Ps>(f)}...};
    if constexpr ((mirrored(A) || ...)) {
        mirrorArgs<Tags>(f, args, std::index_sequence_for<Ps...>{});
    }
    if constexpr (((A == 'p') || ...) && ((A == 'n') || ...)) {
        if (unsigned at = nullInputWithLength<Tags>(args, std::index_sequence_for<Ps...>{}))
            f.refuseNullInput(at);
    }
    return args;
}

// Whether the allocator a call would make its answer with is
// kCFAllocatorNull: the first argument the SDK declares as a CFAllocatorRef,
// which is the one that allocates the object -- a second, where there is
// one, is who frees or grows a buffer the object is given, and is the
// callee's to read.
//
// On a device that allocator hands back no memory and the creation answers
// NULL. The CoreFoundation this host has does not answer so: handed
// kCFAllocatorNull, CFArrayCreate and CFStreamCreateBoundPair fault,
// CFReadStreamCreateWithBytesNoCopy traps, CFDateCreate and a short
// CFStringCreateCopy answer a tagged pointer and CFLocaleCreate an object
// (measured, each in a process of its own). So a call that answers with the
// object, or with nothing but its out-parameters, is not made: invoke answers
// NULL and writes NULL through the slots. One that answers a status is made --
// CoreMedia and CoreVideo take the null allocator and say which of their own
// errors an allocation that failed is, and that is the device's answer too.
template <class P>
constexpr bool isAllocator() {
    return std::is_pointer<P>::value &&
           std::is_same<std::remove_cv_t<std::remove_pointer_t<P>>, __CFAllocator>::value;
}
template <class P>
const void* allocatorIn(const P& v) {
    if constexpr (isAllocator<P>()) return static_cast<const void*>(v);
    else return nullptr;
}
template <class... Ps, size_t... I>
bool madeWithNullAllocator(const Arguments<Ps...>& args, std::index_sequence<I...>) {
    bool found = false;
    const void* first = nullptr;
    ((!found && isAllocator<Ps>() ? (first = allocatorIn(get<I>(args)), found = true) : false), ...);
    return found && first == static_cast<const void*>(kCFAllocatorNull);
}

// The SDK call itself -- made outside the bridge's section where it belongs
// to a family that shares locks with the framework's own threads, and with
// the turn lent as well where it may wait for one of them before it returns.
//
// Which those are the generator says, in tools/generate_bridges.py. OUTSIDE is the
// family, by the start of the name: streams, sockets, hosts and net services,
// emitted as IOS32_GEN_OUTSIDE below. Of those, every one that is handed an
// object that already exists may wait for that object's lock -- or for the
// socket manager's -- and is emitted as IOS32_GEN_WAITS, as is anything listed
// in WAITS by name. Held across such a call, the section is a deadlock as
// soon as the thread it waits for needs it, and not a delay: a framework
// thread that calls into the guest waits for the section without a bound. A
// stream write waits for its connection to open, and a close takes the
// socket off its run loop and waits there for the lock the socket manager's
// thread holds, with the stream's own mutex held against the connection
// queue; the threads on the other side called a framework method the guest
// had replaced and stood in enterBridge behind the caller. And the turn goes
// with the section, as it does for a send that sendBlocksOutsideTheGuest
// names: no guest code runs on this thread for the length of the call, and
// what it waits for may have to run some. See OutsideTheBridge for the
// order the two are given up in.
//
// What comes before the call -- the guest's words read, its tokens resolved,
// its pointees copied into the frame -- and what comes after -- the slots and
// the copies written back, the answer put in the guest's registers -- is
// bridge state and stays inside. The arguments are on this thread's stack by
// then, so nothing another thread does inside the section meanwhile is
// something the call reads; what is written back afterwards asks again whether
// the guest still has the memory mapped.
//
// Every other call is made inside, as it was, and for what it costs to do
// otherwise: giving the section up and taking it back is a round trip on a
// timed recursive mutex, measured at 30 to 70 ns on a forward whose whole
// cost had been 110 to 130, and nearly every generated call is one that
// returns at once and shares nothing with another thread. The family is not
// called often enough for that to be seen. IOS32_GEN_SECTION=1 makes every
// call inside again.
template <class Ret, class... Ps, size_t... I>
Ret callOutside(Frame& f, Ret (*fn)(Ps...), Arguments<Ps...>& args, std::index_sequence<I...>) {
    if (!f.outside()) return fn(get<I>(args)...);
    const OutsideTheBridge out(f.objc(), f.waits());
    return fn(get<I>(args)...);
}

}  // namespace detail

// One generated call: read the guest's arguments, call the SDK, answer.
//
// `Ret` and `Ps...` are deduced from the function itself, so this is the only
// place either side of the boundary is described and neither is written twice.
template <char R, char... A, class Ret, class... Ps>
void invoke(Ret (*fn)(Ps...), Frame& f) {
    static_assert(((A == 'k' || A == 'K' ? 1u : 0u) + ... + 0u) == 0,
                  "a callback argument goes through invokeCb, which knows what "
                  "the callback is called with");
    static_assert(sizeof...(A) == sizeof...(Ps),
                  "the emitted tags and the SDK declaration disagree about how "
                  "many arguments there are");
    // The Frame carries the token slots, so how many one call can hold is
    // fixed. Asked here rather than trusted, because the generator refusing
    // anything past the fourth is a rule in a different file.
    static_assert(((A == 'H' ? 1u : 0u) + ... + 0u) <= Frame::kSlots,
                  "more token out-parameters than the frame has slots");
    static_assert(((detail::mirrored(A) ? 1u : 0u) + ... + 0u) <= Frame::kMirrors,
                  "more copied pointees than the frame keeps");
    ++detail::g_calls;
    // A symbol this SDK declares and the running system does not define. The
    // reference is weak, so it is null here rather than a process dyld would
    // not start -- see IOS32_GEN below. Asked before the arguments and not
    // instead of them: the words still have to come off the stream, and the
    // refusal path below already knows how to answer with nothing.
    if (!fn) f.absent();
    f.calling(reinterpret_cast<const void*>(fn));
    // Read first and then asked, because a refusal is decided by an argument
    // and every argument has to come off the word stream either way -- the
    // guest's pc is moved past this call whatever happens here.
    if constexpr (R == 's') {
        // A struct answer does not come back in registers at all. The caller
        // allocated room for it and passed that address ahead of every
        // declared argument, so it comes off the word stream before them --
        // and the same address is what the call answers with.
        detail::Writer out(f, f.next());
        auto args = detail::takeArguments<A...>(f, detail::Parameters<Ps...>{});
        if (f.refused()) {
            f.reportRefusal();
            // A struct answer the guest will read whatever this does, so it is
            // written zero rather than left as it was.
            ByValue<Ret>::write(out, Ret{});
            f.ret(out.base());
            return;
        }
        Ret r = detail::callOutside(f, fn, args, std::index_sequence_for<Ps...>{});
        // Where the answer goes is asked about again. `out` measured the
        // caller's buffer before the call, and a call that waits is made
        // outside the section: what the guest has mapped is something
        // another of its threads may have changed meanwhile.
        detail::Writer back(f, out.base());
        ByValue<Ret>::write(back, r);
        f.flushSlots();
        f.flushMirrors();
        f.ret(out.base());
    } else if constexpr (std::is_void<Ret>::value) {
        static_assert(R == 'v', "this one returns nothing");
        auto args = detail::takeArguments<A...>(f, detail::Parameters<Ps...>{});
        if (f.refused()) { f.reportRefusal(); return; }
        // Nothing is made and both ends of a pair are null; setting the null
        // allocator as the default is not done to this process either.
        if (detail::madeWithNullAllocator(args, std::index_sequence_for<Ps...>{})) {
            f.noteNullAllocator();
            f.clearSlots();
            f.flushSlots();
            return;
        }
        detail::callOutside(f, fn, args, std::index_sequence_for<Ps...>{});
        f.flushSlots();
        f.flushMirrors();
    } else {
        static_assert(R != 'v', "this one returns something");
        auto args = detail::takeArguments<A...>(f, detail::Parameters<Ps...>{});
        if (f.refused()) {
            f.reportRefusal();
            // Zero, which is what an unbridged symbol's trap leaves behind and
            // what nearly every one of these return types reads as "nothing":
            // a null token, a zero count. Not Security's OSStatus, where zero
            // is success: see Frame::refusedAnswer.
            if constexpr (R == 'q') {
                f.ret64(0);
            } else if constexpr (R == 'V') {
                const uint32_t none[4] = {};
                f.ret128(none);
            } else {
                f.ret(f.template refusedAnswer<Ret>());
            }
            return;
        }
        // An object asked for with the allocator that allocates nothing: see
        // detail::madeWithNullAllocator.
        if constexpr (R == 'h') {
            if (detail::madeWithNullAllocator(args, std::index_sequence_for<Ps...>{})) {
                f.noteNullAllocator();
                f.clearSlots();
                f.flushSlots();
                f.ret(0);
                return;
            }
        }
        Ret r = detail::callOutside(f, fn, args, std::index_sequence_for<Ps...>{});
        // Before the answer, so that a call that hands one back both ways --
        // CVPixelBufferPoolCreatePixelBuffer's status and its buffer -- has
        // written the slot by the time the guest resumes.
        f.flushSlots();
        f.flushMirrors();
        retOut<R>(f, r);
    }
}

// ---- callbacks the callee is finished with when the call returns
//
// A guest function pointer is ARM32 code and a guest block is a literal whose
// invoke is; neither is anything this host can branch to. Where the generator
// can say that the callee calls it only while the call is in progress, on the
// thread that made the call -- see the note above CALLBACK in
// tools/generate_bridges.py for what counts as saying -- the callee is handed a
// thunk instead: host code with the SDK's own type for the parameter, which
// turns its arguments back into guest words and enters the guest through
// ObjCBridge::callGuestPointer, where a hand-written bridge would.
//
// The thunk has to find the call it belongs to, and it cannot be told: a C
// callback has no room for it, and the context beside it is the guest's.
// So the call in progress is kept per thread, innermost first, for exactly as
// long as the callee is running. That is also what makes the rule about
// threads something the thunk enforces rather than assumes. Guest code has
// one register file per guest thread and is entered from the thread that
// owns it; a thunk reached on any other thread, or after its call has
// returned, finds no call of its own there, does not enter the guest, says
// so once and answers zero.
//
// What CallbackShape carries is the generator's statement of the guest side
// of the callback, as the tags of a call are of the function's:
//
//   Ctx      which of the *function's* arguments is the context, or -1. The
//            callback's own 'x' is that argument coming back, and the guest
//            is handed the word it gave.
//   Nonnull  false only where the SDK calls the callback _Nullable, and a
//            null one is then passed on as null. Anywhere else the callee
//            would call through it, so the call is not made.
//   R        what the guest's function answers: 'v' or a number's tag.
//   A...     what it is called with, in order:
//              w n q f c   a number, as in argIn and the other way round
//              h           a token, which becomes the handle a return would
//              x           the context
//              o           a `bool *`: one flag, lent a cell of the guest's
//                          for the length of the callback and copied back
template <int Ctx, bool Nonnull, char R, char... A>
struct CallbackShape {
    static constexpr int ctx = Ctx;
    static constexpr bool nonnull = Nonnull;
    static constexpr char ret = R;
    using Args = detail::TagList<A...>;
};

namespace detail {

// One call that passed a callback, for as long as its callee is running.
struct CallbackRec {
    Frame* frame = nullptr;
    // Which generated function made the call: the address of something only
    // that function's thunk knows. A thunk that finds another function's call
    // innermost has been kept past its own and is not entered. What this
    // cannot tell apart is a thunk kept and then called during a later call
    // of the *same* function on the same thread, which that later call's
    // guest function answers; keeping callees that keep callbacks out is the
    // generator's rule and not this check.
    const void* owner = nullptr;
    // The guest's function pointer, or the address of its block literal.
    uint32_t guest = 0;
    bool block = false;
    // The context as the callee was given it, which is what an 'x' has to be.
    const void* context = nullptr;
    // Set by the first callback that could not be delivered. The rest of the
    // call's callbacks answer zero without entering a guest that has already
    // stopped part way through one.
    bool failed = false;
    CallbackRec* outer = nullptr;
};

inline thread_local CallbackRec* t_callback = nullptr;

// Innermost for the length of a scope, and the one before it again after.
// Not armed for a call that passes no thunk -- a null callback, or a native
// block handed straight through.
class CallbackScope {
public:
    explicit CallbackScope(Frame& f) { rec_.frame = &f; }
    ~CallbackScope() {
        if (armed_) t_callback = rec_.outer;
    }
    CallbackScope(const CallbackScope&) = delete;
    CallbackScope& operator=(const CallbackScope&) = delete;
    CallbackRec& arm() {
        rec_.outer = t_callback;
        t_callback = &rec_;
        armed_ = true;
        return rec_;
    }

private:
    CallbackRec rec_;
    bool armed_ = false;
};

// Something whose address is one generated function's and nothing else's.
template <class Id>
const void* callbackOwner() {
    static const char mark = 0;
    return &mark;
}

// One argument the callee called the thunk with, as the words the guest's
// function takes it in. The reverse of argIn, with the same rule about what
// is not one of the pairs: it does not compile.
template <char tag, class P>
void callbackArg(CallbackRec& rec, unsigned index, P v, std::vector<uint32_t>& words,
                 uint32_t* cell) {
    Frame& f = *rec.frame;
    *cell = 0;
    (void)index;
    if constexpr (tag == 'h') {
        static_assert(std::is_pointer<P>::value, "'h' wants a pointer here");
        static_assert(tokenised<std::remove_pointer_t<P>>(),
                      "'h' wants a pointer to an incomplete type; a complete one "
                      "is the callee's memory, which the guest cannot be given");
        words.push_back(v ? f.objc().handleFor(const_cast<void*>(
                                reinterpret_cast<const void*>(v)))
                          : 0);
    } else if constexpr (tag == 'x') {
        static_assert(std::is_pointer<P>::value &&
                          std::is_void<std::remove_cv_t<std::remove_pointer_t<P>>>::value,
                      "'x' is the `void *` context");
        // The guest's own word, by undoing what argIn<'p'> did to it. Only for
        // the pointer the callee was given: anything else in this position is
        // the callee's, and the generator's reading of the declaration was
        // wrong about what it is.
        if (static_cast<const void*>(v) != rec.context) {
            rec.failed = true;
            words.push_back(0);
        } else {
            words.push_back(v ? static_cast<uint32_t>(
                                    reinterpret_cast<const uint8_t*>(v) - f.memory().base())
                              : 0);
        }
    } else if constexpr (tag == 'o') {
        static_assert(std::is_same<P, bool*>::value, "'o' is a `bool *`");
        // A cell below the caller's stack pointer, one word per argument; see
        // Frame::callerSp for why that memory is free for exactly this long.
        // Well clear of the sp itself, and checked like every other guest
        // write made with the fault handler disarmed.
        const uint32_t at = ((f.callerSp() - 64) & ~3u) - 4 * (index + 1);
        if (!v) {
            words.push_back(0);
        } else if (f.callerSp() < 0x1000 ||
                   f.memory().regionEnd(at) < static_cast<uint64_t>(at) + 4 ||
                   !f.memory().isWritable(at)) {
            rec.failed = true;
            words.push_back(0);
        } else {
            f.memory().template write<uint32_t>(at, *v ? 1u : 0u);
            *cell = at;
            words.push_back(at);
        }
    } else if constexpr (tag == 'w') {
        using S = StorageT<P>;
        static_assert(std::is_integral<S>::value && sizeof(S) <= 4,
                      "'w' is an integer of at most one guest word");
        if constexpr (std::is_same<S, bool>::value) {
            words.push_back(v ? 1u : 0u);
        } else if constexpr (std::is_signed<S>::value) {
            // Extended the way the guest's own caller would have: its callee
            // reads a `short` as the whole register.
            words.push_back(static_cast<uint32_t>(static_cast<int32_t>(static_cast<S>(v))));
        } else {
            words.push_back(static_cast<uint32_t>(static_cast<S>(v)));
        }
    } else if constexpr (tag == 'n') {
        using S = StorageT<P>;
        static_assert(std::is_integral<S>::value && sizeof(S) == 8,
                      "'n' is the host's eight bytes into the guest's four");
        words.push_back(static_cast<uint32_t>(static_cast<S>(v)));
    } else if constexpr (tag == 'q') {
        using S = StorageT<P>;
        static_assert(sizeof(S) == 8, "'q' is two guest words");
        uint64_t bits;
        if constexpr (std::is_floating_point<S>::value) {
            __builtin_memcpy(&bits, &v, 8);
        } else {
            static_assert(std::is_integral<S>::value,
                          "'q' wants a 64-bit integer or a double");
            bits = static_cast<uint64_t>(static_cast<S>(v));
        }
        words.push_back(static_cast<uint32_t>(bits));
        words.push_back(static_cast<uint32_t>(bits >> 32));
    } else if constexpr (tag == 'f') {
        static_assert(std::is_same<P, float>::value, "'f' is a single, and stays one");
        words.push_back(floatToBits(v));
    } else if constexpr (tag == 'c') {
        static_assert(std::is_same<P, double>::value, "'c' is a CGFloat");
        words.push_back(floatToBits(static_cast<float>(v)));
    } else {
        static_assert(never<P>, "unknown callback argument tag");
    }
}

// What a lent cell holds once the guest's function has returned, back where
// the callee reads it.
template <char tag, class P>
void callbackBack(CallbackRec& rec, P v, uint32_t cell) {
    if constexpr (tag == 'o') {
        if (cell && v) *v = (rec.frame->memory().template read<uint32_t>(cell) & 0xFFu) != 0;
    } else {
        (void)rec;
        (void)v;
        (void)cell;
    }
}

// The guest's answer, r0 and r1, as the type the callee expects back.
template <char tag, class R>
R callbackRet(uint64_t r) {
    if constexpr (std::is_void<R>::value) {
        static_assert(tag == 'v', "this callback answers nothing");
        (void)r;
    } else if constexpr (tag == 'w' || tag == 'n') {
        using S = StorageT<R>;
        static_assert(std::is_integral<S>::value, "'w'/'n' want an integer or an enum");
        static_assert(tag == 'w' ? sizeof(S) <= 4 : sizeof(S) == 8,
                      "the tag and the SDK disagree about this answer's width");
        if constexpr (std::is_same<S, bool>::value) {
            // One byte in a register whose other three are whatever was there.
            return static_cast<R>((r & 0xFFu) != 0);
        } else if constexpr (std::is_signed<S>::value) {
            return static_cast<R>(static_cast<S>(static_cast<int32_t>(r)));
        } else {
            return static_cast<R>(static_cast<S>(static_cast<uint32_t>(r)));
        }
    } else if constexpr (tag == 'q') {
        using S = StorageT<R>;
        static_assert(sizeof(S) == 8, "'q' is two guest words");
        if constexpr (std::is_floating_point<S>::value) {
            S d;
            __builtin_memcpy(&d, &r, 8);
            return d;
        } else {
            return static_cast<R>(static_cast<S>(r));
        }
    } else if constexpr (tag == 'f') {
        static_assert(std::is_same<R, float>::value, "'f' is a single");
        return bitsToFloat<float>(static_cast<uint32_t>(r));
    } else if constexpr (tag == 'c') {
        static_assert(std::is_same<R, double>::value, "'c' is a CGFloat");
        return static_cast<double>(bitsToFloat<float>(static_cast<uint32_t>(r)));
    } else {
        static_assert(never<R>, "unknown callback return tag");
    }
}

template <class Id, class Shape, class Ret, class... Ps, size_t... I>
Ret callbackCall(CallbackRec& rec, std::index_sequence<I...>, Ps... ps) {
    Frame& f = *rec.frame;
    std::vector<uint32_t> words;
    words.reserve(2 * sizeof...(Ps) + 1);
    uint32_t target = rec.guest;
    if (rec.block) {
        // A block's function takes the literal where a method takes self, and
        // is read out of it now: the literal is the guest's to change.
        if (f.memory().regionEnd(rec.guest) < static_cast<uint64_t>(rec.guest) + 16) {
            rec.failed = true;
        } else {
            target = f.memory().template read<uint32_t>(rec.guest + 12);
            words.push_back(rec.guest);
        }
    }
    uint32_t cells[sizeof...(Ps) + 1] = {};
    (callbackArg<Shape::Args::at(I), Ps>(rec, static_cast<unsigned>(I), ps, words,
                                         &cells[I]),
     ...);
    if (rec.failed || !target) {
        rec.failed = true;
        noteCallback(Id::name(), "the callee called it with something the guest "
                                 "cannot be handed");
        return Ret();
    }
    const size_t in_core = words.size() < 4 ? words.size() : 4;
    const std::vector<uint32_t> core(words.begin(), words.begin() + in_core);
    const std::vector<uint32_t> stack(words.begin() + in_core, words.end());
    uint64_t result = 0;
    std::string why;
    if (!f.objc().callGuestPointer(target, core, stack, &result, &why)) {
        rec.failed = true;
        noteCallback(Id::name(), why.c_str());
        return Ret();
    }
    (callbackBack<Shape::Args::at(I), Ps>(rec, ps, cells[I]), ...);
    return callbackRet<Shape::ret, Ret>(result);
}

template <class Id, class Shape, class Ret, class... Ps>
Ret callbackEnter(Ps... ps) {
    static_assert(Shape::Args::size == sizeof...(Ps),
                  "the emitted callback tags and the SDK's type for it disagree "
                  "about how many arguments it is called with");
    CallbackRec* rec = t_callback;
    if (!rec || rec->owner != callbackOwner<Id>()) {
        noteCallback(Id::name(), "it was called with no call of its own in "
                                 "progress on this thread");
        return Ret();
    }
    if (rec->failed) return Ret();
    return callbackCall<Id, Shape, Ret, Ps...>(*rec, std::index_sequence_for<Ps...>{},
                                               ps...);
}

// What the callee is handed, by the SDK's type for the parameter: a function
// for a function pointer and a block for a block. Neither captures anything
// -- the call it belongs to is found, not carried -- so both are constants.
template <class Id, class Shape, class T> struct CallbackOf;
template <class Id, class Shape, class Ret, class... Ps>
struct CallbackOf<Id, Shape, Ret (*)(Ps...)> {
    static constexpr bool kBlock = false;
    static Ret thunk(Ps... ps) { return callbackEnter<Id, Shape, Ret, Ps...>(ps...); }
    static auto host() -> Ret (*)(Ps...) { return &thunk; }
};
#if defined(__BLOCKS__)
template <class Id, class Shape, class Ret, class... Ps>
struct CallbackOf<Id, Shape, Ret (^)(Ps...)> {
    static constexpr bool kBlock = true;
    static auto host() -> Ret (^)(Ps...) {
        return ^Ret(Ps... ps) {
            return callbackEnter<Id, Shape, Ret, Ps...>(ps...);
        };
    }
};
#endif

template <class Id, class Shape, class Tags, size_t I, class... Ps>
void callbackArgAt(Frame& f, CallbackScope& scope, Arguments<Ps...>& args) {
    if constexpr (Tags::at(I) == 'k' || Tags::at(I) == 'K') {
        using T = decltype(typeAt<I>(args));
        using Of = CallbackOf<Id, Shape, T>;
        static_assert(Of::kBlock == (Tags::at(I) == 'K'),
                      "the tag and the SDK disagree about whether this callback "
                      "is a block");
        const uint32_t word = f.callbackWord();
        if (!word) {
            // No callback. Where the SDK says that is allowed it means
            // something -- a collection left unsorted -- and anywhere else
            // the callee would call through the null.
            if constexpr (Shape::nonnull) {
                f.refuseCallback("the call was not made, because the guest "
                                 "passed null and the SDK does not say the "
                                 "callback may be");
            }
            return;
        }
        if constexpr (Of::kBlock) {
            if (!f.objc().isGuestBlockLiteral(word)) {
                // Not a literal of the guest's. A block of this side's that
                // the guest was handed as a token is passed back as itself;
                // anything else is not a block.
                void* native = f.objc().tokenFor(word);
                if (!native) {
                    f.refuseCallback("the call was not made, because what the "
                                     "guest passed is not a block");
                    return;
                }
                get<I>(args) = reinterpret_cast<T>(native);
                return;
            }
        } else {
            // Code the guest has mapped, whichever instruction set bit 0
            // names. A function pointer is nothing else.
            const uint32_t at = word & ~1u;
            if (f.memory().regionEnd(at) <= at) {
                f.refuseCallback("the call was not made, because what the "
                                 "guest passed is not code it has mapped");
                return;
            }
        }
        CallbackRec& rec = scope.arm();
        rec.owner = callbackOwner<Id>();
        rec.guest = word;
        rec.block = Of::kBlock;
        if constexpr (Shape::ctx >= 0) {
            static_assert(Tags::at(Shape::ctx) == 'p',
                          "the context is a `void *` argument of the call");
            rec.context = static_cast<const void*>(get<Shape::ctx>(args));
        }
        get<I>(args) = Of::host();
    }
}

template <class Id, class Shape, class Tags, class... Ps, size_t... I>
void callbackArgs(Frame& f, CallbackScope& scope, Arguments<Ps...>& args,
                  std::index_sequence<I...>) {
    (callbackArgAt<Id, Shape, Tags, I, Ps...>(f, scope, args), ...);
}

}  // namespace detail

// invoke(), for a call one of whose arguments is a callback. `Id` is a type
// of the generated function's own, which names it in a log line and tells its
// thunk apart from every other function's; `Shape` is the callback's.
template <class Id, class Shape, char R, char... A, class Ret, class... Ps>
void invokeCb(Ret (*fn)(Ps...), Frame& f) {
    using Tags = detail::TagList<A...>;
    static_assert(sizeof...(A) == sizeof...(Ps),
                  "the emitted tags and the SDK declaration disagree about how "
                  "many arguments there are");
    static_assert(((A == 'k' || A == 'K' ? 1u : 0u) + ... + 0u) == 1,
                  "exactly one callback: a thread keeps one call's, innermost");
    static_assert(R != 's', "a callback beside a struct return is not generated");
    static_assert(((A == 'H' ? 1u : 0u) + ... + 0u) <= Frame::kSlots,
                  "more token out-parameters than the frame has slots");
    static_assert(((detail::mirrored(A) ? 1u : 0u) + ... + 0u) <= Frame::kMirrors,
                  "more copied pointees than the frame keeps");
    ++detail::g_calls;
    if (!fn) f.absent();
    f.calling(reinterpret_cast<const void*>(fn));
    auto args = detail::takeArguments<A...>(f, detail::Parameters<Ps...>{});
    // Innermost on this thread from here until the callee has returned, which
    // is the whole of the time its thunk may be called.
    detail::CallbackScope scope(f);
    detail::callbackArgs<Id, Shape, Tags>(f, scope, args, std::index_sequence_for<Ps...>{});
    if (f.refused()) {
        f.reportRefusal();
        if constexpr (!std::is_void<Ret>::value) {
            if constexpr (R == 'q') f.ret64(0); else f.ret(f.template refusedAnswer<Ret>());
        }
        return;
    }
    // As invoke does: see detail::madeWithNullAllocator.
    if constexpr (R == 'h' || R == 'v') {
        if (detail::madeWithNullAllocator(args, std::index_sequence_for<Ps...>{})) {
            f.noteNullAllocator();
            f.clearSlots();
            f.flushSlots();
            if constexpr (R == 'h') f.ret(0);
            return;
        }
    }
    if constexpr (std::is_void<Ret>::value) {
        static_assert(R == 'v', "this one returns nothing");
        detail::callOutside(f, fn, args, std::index_sequence_for<Ps...>{});
        f.flushSlots();
        f.flushMirrors();
    } else {
        static_assert(R != 'v', "this one returns something");
        Ret r = detail::callOutside(f, fn, args, std::index_sequence_for<Ps...>{});
        f.flushSlots();
        f.flushMirrors();
        retOut<R>(f, r);
    }
}

}  // namespace gen
}  // namespace ios32

// One generated entry point. The type is the SDK's own, taken from the
// declaration in the header, so nothing here restates a signature.
//
// The reference is weak, and that is what lets this host load on an iOS older
// than the SDK it was built against -- which is the whole point of a
// deployment target and was not true until it was. The table is emitted from
// the newest SDK's headers, the generator decides what to emit by asking the
// compiler whether a call would build, and the compiler answers about the SDK:
// a function with no availability annotation on it, of which
// CGPDFContextSetIDTree is one, looks callable at any deployment target. A
// strong reference to it is then a binary dyld will not start anywhere the
// symbol is missing, and one such function stops every app on the phone --
// four thousand call sites, all of them fine, and the process dies before its
// first line over the one that is not there.
//
// It is declared beside the call rather than redeclared, and the difference is
// the whole of why this works. `#fn` is the name as the generator wrote it and
// `decltype(fn)` is the type the header gives it, and those are two different
// questions once a header answers the name with a macro: CGGeometry.h says
// `#define CGPointEqualToPoint __CGPointEqualToPoint` and points it at a
// `static inline` of its own, which is not a symbol any library exports and so
// is not something that can be imported at all, weakly or otherwise. Five
// entries are that shape. So the declaration takes its type from whatever the
// header ended up meaning and its *symbol* from the name the table holds --
// which is the name tools/generate_bridges.py read out of the framework's .tbd, and
// therefore a symbol that exists.
//
// Which also closes something that was open before: the entry answering to
// `_CGPointEqualToPoint` did not call `_CGPointEqualToPoint`, it called the
// header's inline copy. Harmless for those five, since the two are the same
// arithmetic, but the table is a claim about symbols and it may as well be
// true. Nothing about the signature is restated either way -- the type still
// comes from the header and can still only be wrong by the header being wrong.
//
// What weakness does not weaken is the link. A symbol no library in the SDK
// exports is still an error at link time -- weak_import decides what happens
// when the symbol is *absent at run time*, not whether it has to exist -- so
// the .tbd filter in tools/generate_bridges.py is still the proof that this file
// links, and it is now the same proof that every asm name below resolves.
//
// See invoke() above for the other half: a null one is answered rather than
// called, with the zero an unbridged import would have left.
#define IOS32_GEN(fn, ...)                                              \
    extern "C" __attribute__((weak_import))                             \
        decltype(fn) ios32_weak_##fn __asm("_" #fn);                    \
    static void gen_##fn(::ios32::gen::Frame& f) {                      \
        ::ios32::gen::invoke<__VA_ARGS__>(&ios32_weak_##fn, f);         \
    }

// The same, for a function of a family that shares locks with the framework's
// own threads: the SDK call is made outside the bridge's section. The
// generator's OUTSIDE prefixes say which; see detail::callOutside.
#define IOS32_GEN_OUTSIDE(fn, ...)                                      \
    extern "C" __attribute__((weak_import))                             \
        decltype(fn) ios32_weak_##fn __asm("_" #fn);                    \
    static void gen_##fn(::ios32::gen::Frame& f) {                      \
        f.madeOutsideTheSection();                                      \
        ::ios32::gen::invoke<__VA_ARGS__>(&ios32_weak_##fn, f);         \
    }

// And for one that may wait for another thread before it returns: outside the
// section, with the turn lent. The generator's WAITS table and its rule for
// the family say which; see detail::callOutside.
#define IOS32_GEN_WAITS(fn, ...)                                        \
    extern "C" __attribute__((weak_import))                             \
        decltype(fn) ios32_weak_##fn __asm("_" #fn);                    \
    static void gen_##fn(::ios32::gen::Frame& f) {                      \
        f.waitsForAnotherThread();                                      \
        ::ios32::gen::invoke<__VA_ARGS__>(&ios32_weak_##fn, f);         \
    }

// The same, for a name that is an overload set rather than a function once the
// SDK's header has been read as C++. libc++ declares a `float` and a
// `long double` frexp beside math.h's `double` one, so `frexp` alone has no
// type to deduce from and the whole family -- nearbyint, remquo, scalbn, ilogb
// and eighteen more -- used to be refused for it. `gen_sig_<fn>` is emitted
// immediately above each of these by the generator and is the SDK's own
// declaration, so the signature is still written down exactly once and still
// comes from the header. static_cast rather than a C cast because it resolves
// the overload set and will not compile if none of the candidates matches,
// where a C cast would call whichever it found through the wrong signature.
//
// Weak for the same reason as IOS32_GEN, and typed off `gen_sig_<fn>` because
// `decltype(fn)` is what an overload set does not have. The static_cast is kept
// even though the declaration below is already that type: it is what fails the
// build if the emitted signature and the header ever stop agreeing, which is
// the one thing this file is not allowed to get quietly wrong.
#define IOS32_GEN_AS(fn, ...)                                           \
    extern "C" __attribute__((weak_import))                             \
        std::remove_pointer_t<gen_sig_##fn> ios32_weak_##fn             \
            __asm("_" #fn);                                             \
    static void gen_##fn(::ios32::gen::Frame& f) {                      \
        ::ios32::gen::invoke<__VA_ARGS__>(                              \
            static_cast<gen_sig_##fn>(&ios32_weak_##fn), f);            \
    }

// The same, for a function that takes a callback it is finished with when it
// returns. `shape` is an IOS32_CB(...): the callback's own tags, which the
// function's tags have no room for. See CallbackShape. The struct is what
// makes each generated function's thunk its own.
#define IOS32_CB(...) ::ios32::gen::CallbackShape<__VA_ARGS__>
#define IOS32_GEN_CB(fn, shape, ...)                                    \
    extern "C" __attribute__((weak_import))                             \
        decltype(fn) ios32_weak_##fn __asm("_" #fn);                    \
    struct gen_cb_##fn {                                                \
        static const char* name() { return "_" #fn; }                   \
    };                                                                  \
    static void gen_##fn(::ios32::gen::Frame& f) {                      \
        ::ios32::gen::invokeCb<gen_cb_##fn, shape, __VA_ARGS__>(        \
            &ios32_weak_##fn, f);                                       \
    }
