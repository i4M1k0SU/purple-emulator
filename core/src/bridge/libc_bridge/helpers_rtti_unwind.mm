// Part of core/src/bridge/libc_bridge.mm: the floating-point helpers, RTTI as the guest's C++ runtime lays it out, catch matching and the unwinder's records.
// ------------------------------------------------------------- dispatch

// The libgcc/compiler-rt floating point helpers, kept out of the dispatch
// chain that calls it.
//
// Its own function, and marked noinline, because the chain in
// LibcBridge::call is walked by every bridged symbol and the block below is
// twenty-odd `if`s that almost none of them can match. Inlined into the chain
// it pushed the handlers a hot guest actually reaches further apart, and the
// suite's polling-callback share fell five points -- below its bound in six
// interleaved runs out of six. Behind a call, the chain is as dense as it was
// and only a name beginning with three underscores pays anything.
__attribute__((noinline)) bool floatHelper(const Sym& sym, Args& a,
                                           CpuState& cpu) {
// The libgcc/compiler-rt floating point helpers, in both spellings.
//
// A compiler targeting armv7 emits calls for the operations it cannot
// express inline, and it emits either the plain name or the `...vfp` one
// depending on how it was told to pass floating point. Which register file
// the guest used does not survive into this bridge -- the interpreter hands
// arguments over the same way for both -- so the two names answer alike.
//
// Written out as a pair of Sym comparisons per operation rather than by
// stripping the suffix and comparing strings. Both matter: taking a
// substring allocates, and comparing a std::string against a literal is a
// strlen and a call the compiler does not fold, where Sym's operator== is
// two compares against constants. This block sits on the chain every libc
// symbol walks, and the first version of it -- which did both -- cost the
// suite's polling-callback share enough to fail its bound twice out of two
// interleaved runs. See bridge_sym.h.
//
// The comparisons are the reason any of this matters rather than tidiness.
// __unordsf2 is how a compiler asks "is either of these a NaN", which is
// what an ordinary `<` on floats becomes once it has to be careful;
// unbridged it trapped inside -touchesBegan:withEvent:, so an app that
// reached it could not be touched at all. One staged app imports twenty-six of
// these in the plain spelling.
if (sym == "___addsf3" || sym == "___addsf3vfp" ||
    sym == "___subsf3" || sym == "___subsf3vfp" ||
    sym == "___mulsf3" || sym == "___mulsf3vfp" ||
    sym == "___divsf3" || sym == "___divsf3vfp") {
    float x = a.nextf(), y = a.nextf();
    float v = (sym == "___addsf3" || sym == "___addsf3vfp")   ? x + y
              : (sym == "___subsf3" || sym == "___subsf3vfp") ? x - y
              : (sym == "___mulsf3" || sym == "___mulsf3vfp") ? x * y
                                                              : x / y;
    retf(cpu, v);
    return true;
}
if (sym == "___negsf2" || sym == "___negsf2vfp") { retf(cpu, -a.nextf()); return true; }
// x to an integer power, by squaring, as compiler-rt computes it: a negative
// power is the reciprocal of the positive one. What clang calls for
// __builtin_powi, and pow(x, n) with a constant integer n under -ffast-math.
if (sym == "___powisf2" || sym == "___powidf2") {
    const bool single = sym == "___powisf2";
    double x = single ? a.nextf() : a.nextd();
    const int32_t n = static_cast<int32_t>(a.next());
    double r = 1;
    for (uint32_t m = n < 0 ? 0u - static_cast<uint32_t>(n) : static_cast<uint32_t>(n); m; m >>= 1) {
        if (m & 1) r *= x;
        x *= x;
    }
    if (n < 0) r = 1 / r;
    if (single) retf(cpu, static_cast<float>(r));
    else retd(cpu, r);
    return true;
}
if (sym == "___adddf3" || sym == "___adddf3vfp" ||
    sym == "___subdf3" || sym == "___subdf3vfp" ||
    sym == "___muldf3" || sym == "___muldf3vfp" ||
    sym == "___divdf3" || sym == "___divdf3vfp") {
    double x = a.nextd(), y = a.nextd();
    double v = (sym == "___adddf3" || sym == "___adddf3vfp")   ? x + y
               : (sym == "___subdf3" || sym == "___subdf3vfp") ? x - y
               : (sym == "___muldf3" || sym == "___muldf3vfp") ? x * y
                                                               : x / y;
    retd(cpu, v);
    return true;
}
if (sym == "___negdf2" || sym == "___negdf2vfp") { retd(cpu, -a.nextd()); return true; }
// The comparisons: three-way for the libgcc spelling, a predicate for the
// vfp one. See floatCompare, which the interpreter's own loop answers them
// with as well.
{
    FloatCmp kind;
    bool vfp = false, single = false;
    if (floatCompareFor(sym.c_str(), &kind, &vfp, &single)) {
        const double x = single ? a.nextf() : a.nextd();
        const double y = single ? a.nextf() : a.nextd();
        ret32(cpu, static_cast<uint32_t>(floatCompare(kind, vfp, x, y)));
        return true;
    }
}
if (sym == "___extendsfdf2" || sym == "___extendsfdf2vfp") { retd(cpu, a.nextf()); return true; }
if (sym == "___truncdfsf2" || sym == "___truncdfsf2vfp") {
    retf(cpu, static_cast<float>(a.nextd()));
    return true;
}
if (sym == "___floatsisf" || sym == "___floatsisfvfp") {
    retf(cpu, static_cast<float>(static_cast<int32_t>(a.next())));
    return true;
}
if (sym == "___floatsidf" || sym == "___floatsidfvfp") {
    retd(cpu, static_cast<double>(static_cast<int32_t>(a.next())));
    return true;
}
if (sym == "___floatunssisf" || sym == "___floatunssisfvfp") {
    retf(cpu, static_cast<float>(a.next()));
    return true;
}
if (sym == "___floatunssidf" || sym == "___floatunssidfvfp") {
    retd(cpu, static_cast<double>(a.next()));
    return true;
}
// Saturating, for the reason ___fixdfdi saturates below: a value past the
// range is undefined if it is simply cast, and the guest reaches these from
// ordinary arithmetic where an overflow is survivable on a device.
if (sym == "___fixsfsi" || sym == "___fixsfsivfp" ||
    sym == "___fixdfsi" || sym == "___fixdfsivfp" ||
    sym == "___fixunssfsi" || sym == "___fixunssfsivfp" ||
    sym == "___fixunsdfsi" || sym == "___fixunsdfsivfp") {
    const bool single = (sym == "___fixsfsi" || sym == "___fixsfsivfp" ||
                         sym == "___fixunssfsi" || sym == "___fixunssfsivfp");
    const double v = single ? a.nextf() : a.nextd();
    const bool signed_result =
        (sym == "___fixsfsi" || sym == "___fixsfsivfp" ||
         sym == "___fixdfsi" || sym == "___fixdfsivfp");
    if (v != v) { ret32(cpu, 0); return true; }
    if (signed_result) {
        int32_t r = v >= 2147483648.0    ? INT32_MAX
                    : v <= -2147483648.0 ? INT32_MIN
                                         : static_cast<int32_t>(v);
        ret32(cpu, static_cast<uint32_t>(r));
    } else {
        uint32_t r = v <= 0.0            ? 0
                     : v >= 4294967296.0 ? UINT32_MAX
                                         : static_cast<uint32_t>(v);
        ret32(cpu, r);
    }
    return true;
}
    return false;
}

namespace {
// The Itanium C++ ABI's RTTI, in the guest's 32-bit layout. Kinds of type_info
// are told apart by which vtable their vptr names and by nothing else -- there
// is no tag in the object, which is why __dynamic_cast cannot be written
// without knowing the addresses.
//
//   __class_type_info      { vptr, name }                       -- no bases
//   __si_class_type_info   { vptr, name, base }                 -- one, at 0
//   __vmi_class_type_info  { vptr, name, flags, count, base[] } -- the rest
//
// and a base is { const __class_type_info* type; long offset_flags; }, whose
// low byte is flags and whose remainder is a signed offset.
//
// Two more kinds are recognised and not walked. A pointer type_info is the one
// a `catch (Foo*)` names, and knowing it apart from the rest is what says the
// handler wants the pointer's value rather than the address it is kept at; an
// enum one is named by `catch (SomeEnum)`. Neither has bases, so both come out
// of the walk below at the first test that is not a class kind.
constexpr uint32_t kSiBase = 8;
constexpr uint32_t kVmiBaseCount = 12;
constexpr uint32_t kVmiBases = 16;
constexpr uint32_t kVmiBaseSize = 8;
constexpr uint32_t kBaseVirtual = 1;
constexpr uint32_t kBasePublic = 2;
constexpr int kBaseOffsetShift = 8;
//   __pbase_type_info      { vptr, name, flags, pointee }
// whose flags are the pointee's qualifiers in the low three bits (const,
// volatile, restrict) and "incomplete" bits above them.
constexpr uint32_t kPtrFlags = 8;
constexpr uint32_t kPtrPointee = 12;
constexpr uint32_t kPtrSize = 16;
constexpr uint32_t kPtrConst = 1;
constexpr uint32_t kPtrQualifiers = 7;
// A hierarchy deeper or wider than this is not one a compiler produced, and
// following it would be following whatever the numbers happened to be.
constexpr int kRttiMaxDepth = 64;
constexpr uint32_t kRttiMaxBases = 64;

// Which kind the type_info at `t` is, as an index into rtti_vptr_, or -1 for a
// vptr that is none of them.
//
// `own` is the second table a catch reads by: the stand-in vtables the records
// this side builds for the guest carry when the guest bound no vtable of that
// kind (ObjCBridge::cxxRuntimeSymbol). A cast is not given it -- see
// rtti_own_vptr_.
enum : int { kRttiClass = 0, kRttiSi = 1, kRttiVmi = 2, kRttiPointer = 3,
             kRttiEnum = 4, kRttiFundamental = 5, kRttiKinds = 6 };
int rttiKind(const GuestMemory& memory, uint32_t t, const uint32_t vptr[kRttiKinds],
             const uint32_t* own = nullptr) {
    if (memory.regionEnd(t) < static_cast<uint64_t>(t) + 8) return -1;
    const uint32_t v = memory.read<uint32_t>(t);
    if (!v) return -1;
    for (int i = 0; i < kRttiKinds; ++i)
        if (v == vptr[i] || (own && v == own[i])) return i;
    return -1;
}

// A type_info's mangled name compared with another's, or with a literal. Two
// images each carry their own copy of a type_info for a type neither exports,
// and the fundamental ones have no kind this side learned, so the name is the
// only thing left that says they are one type.
bool rttiNameAt(const GuestMemory& memory, uint32_t t, char out[128]) {
    out[0] = 0;
    if (!t || memory.regionEnd(t) < static_cast<uint64_t>(t) + 8) return false;
    uint32_t p = memory.read<uint32_t>(t + 4);
    int i = 0;
    for (; i < 127 && p && memory.regionEnd(p) > p; ++i, ++p) {
        const char c = static_cast<char>(memory.read<uint8_t>(p));
        if (!c) break;
        out[i] = c;
    }
    out[i] = 0;
    return i > 0 && i < 127;
}
}  // namespace

// The five vtable addresses every type_info in the guest points at, learned
// from what this side bound them to. Once: a guest binds its imports at load
// and they do not move, and the first cast or throw is where the answer is
// first wanted.
void LibcBridge::lookUpRtti(ObjCBridge& objc) {
    if (rtti_looked_up_) return;
    rtti_looked_up_ = true;
    static const char* const kVtables[kRttiKinds] = {
        "__ZTVN10__cxxabiv117__class_type_infoE",
        "__ZTVN10__cxxabiv120__si_class_type_infoE",
        "__ZTVN10__cxxabiv121__vmi_class_type_infoE",
        "__ZTVN10__cxxabiv119__pointer_type_infoE",
        "__ZTVN10__cxxabiv116__enum_type_infoE",
        "__ZTVN10__cxxabiv123__fundamental_type_infoE",
    };
    for (int i = 0; i < kRttiKinds; ++i) {
        const uint32_t v = objc.boundDataSymbol(kVtables[i]);
        // A vtable's address is not what an object's vptr holds: the vptr
        // points past the offset-to-top and type_info words every vtable
        // begins with, which on a 32-bit guest is eight bytes.
        rtti_vptr_[i] = v ? v + 8 : 0;
    }
    NSLog(@"ios32: C++ RTTI vtables at %#x, %#x, %#x, %#x, %#x, %#x "
          @"(class, si, vmi, pointer, enum, fundamental); this side's "
          @"stand-ins at %#x, %#x, %#x, %#x, %#x, %#x",
          rtti_vptr_[0], rtti_vptr_[1], rtti_vptr_[2], rtti_vptr_[3],
          rtti_vptr_[4], rtti_vptr_[5], rtti_own_vptr_[0], rtti_own_vptr_[1],
          rtti_own_vptr_[2], rtti_own_vptr_[3], rtti_own_vptr_[4],
          rtti_own_vptr_[5]);
}

// Whether a catch of `want` takes a `have` thrown as the object at `obj`.
//
// The rule this implements is [except.handle]: a handler matches when the two
// types are the same, or when the handler's is an unambiguous public base of
// the thrown one -- which is the walk __dynamic_cast already does, over the
// same graph, and is why this is next to it. Everything else answers -1 rather
// than 0, and the caller stops the run and says which two types it was.
//
// A thrown pointer has a conversion table of its own -- to a pointer to an
// unambiguous public base, to `void*`, to a more qualified pointer -- and that
// is cxxPointerCatch below. What is still not here is a pointer to member and
// `std::nullptr_t`; the refusal is what will say when one arrives, with both
// mangled names in it.
int LibcBridge::cxxCatchAt(GuestMemory& memory, uint32_t have, uint32_t want,
                           uint32_t obj, uint32_t* at) const {
    *at = obj;
    if (!have || !want) return -1;
    const int have_kind = rttiKind(memory, have, rtti_vptr_, rtti_own_vptr_);
    const int want_kind = rttiKind(memory, want, rtti_vptr_, rtti_own_vptr_);
    // A pointer is thrown as a pointer-sized value and caught by value, so what
    // the handler is given is the value and not where it was kept. libstdc++
    // does this same step before it matches anything, for the same reason.
    if (have_kind == kRttiPointer) {
        if (memory.regionEnd(obj) < static_cast<uint64_t>(obj) + 4) return -1;
        *at = memory.read<uint32_t>(obj);
    }
    // The same type_info object, which is what every catch of the type that was
    // actually thrown comes to: a type has one type_info per image and the
    // catch table holds that same address.
    if (have == want) return 1;
    if (have_kind < 0 || want_kind < 0) return -1;
    // A fundamental type -- `int`, `char`, `void` -- converts to nothing and
    // nothing converts to it: __fundamental_type_info has no __do_catch of its
    // own, and type_info's is "the same type". Two records are the same type
    // when they are one object, which was answered above, or carry one name.
    // So a class thrown past a `catch (int)` is passed on, and so is an int
    // past a catch of a class or of a pointer.
    if (have_kind == kRttiFundamental || want_kind == kRttiFundamental) {
        char have_name[128], want_name[128];
        return have_kind == want_kind && rttiNameAt(memory, have, have_name) &&
               rttiNameAt(memory, want, want_name) &&
               strcmp(have_name, want_name) == 0 ? 1 : 0;
    }
    const bool have_class = have_kind <= kRttiVmi;
    const bool want_class = want_kind <= kRttiVmi;
    // A catch by base class. Ambiguous is not a catch -- the standard wants the
    // base unambiguous -- and answering 0 there is what a real runtime answers,
    // not a guess.
    if (have_class && want_class) {
        uint32_t found_at = obj;
        int found = 0;
        findSubobject(memory, obj, have, want, 0, &found_at, &found);
        if (found == 1) {
            *at = found_at;
            return 1;
        }
        return 0;
    }
    // Kinds that cannot be one another whatever the types are: an object is
    // never taken by a handler for a pointer or an enum, and two different
    // enums have no conversion between them. Saying 0 here rather than -1 is
    // what keeps a catch that simply does not apply -- which is most of the
    // catches on any chain -- from stopping the run.
    if (have_kind != kRttiPointer || want_kind != kRttiPointer) return 0;
    // Two different pointer types, which is the one pair left that could go
    // either way: pointer-to-derived is caught by pointer-to-base, and
    // anything is caught by `void*`. Both need the pointee chain.
    return cxxPointerCatch(memory, have, want, at);
}

// [except.handle] for a thrown pointer, as libstdc++'s
// __pbase_type_info::__do_catch and __pointer_type_info::__pointer_catch
// decide it. Level by level down the two pointee chains:
//
//   - the handler may add qualifiers and may not drop any, and below the
//     first level it may add them only while every level above is const
//     (`T**` is not caught as `const T**`, and is as `const T* const*`);
//   - at the first level a handler for `void*` takes any object pointer;
//   - at the first level a pointer to a class is taken by a pointer to an
//     unambiguous public base of it, and the handler is given the address of
//     that base rather than of the object;
//   - otherwise the pointees have to be the same type.
int LibcBridge::cxxPointerCatch(GuestMemory& memory, uint32_t have, uint32_t want,
                                uint32_t* at) const {
    bool all_const = true;
    for (int level = 0; level < kRttiMaxDepth; ++level) {
        if (!all_const) return 0;
        if (memory.regionEnd(have) < static_cast<uint64_t>(have) + kPtrSize ||
            memory.regionEnd(want) < static_cast<uint64_t>(want) + kPtrSize)
            return -1;
        const uint32_t have_q = memory.read<uint32_t>(have + kPtrFlags) & kPtrQualifiers;
        const uint32_t want_q = memory.read<uint32_t>(want + kPtrFlags) & kPtrQualifiers;
        if (have_q & ~want_q) return 0;
        if (!(want_q & kPtrConst)) all_const = false;
        const uint32_t have_to = memory.read<uint32_t>(have + kPtrPointee);
        const uint32_t want_to = memory.read<uint32_t>(want + kPtrPointee);
        if (!have_to || !want_to) return -1;
        if (have_to == want_to) return 1;
        char have_name[128], want_name[128];
        const bool named = rttiNameAt(memory, have_to, have_name) &&
                           rttiNameAt(memory, want_to, want_name);
        // `void` is "v" and a function type begins with 'F'; neither has a
        // kind this side learned a vtable for, and the names are what
        // libstdc++'s own comparison comes to.
        if (level == 0 && named && !strcmp(want_name, "v"))
            return have_name[0] == 'F' ? 0 : 1;
        const int have_kind = rttiKind(memory, have_to, rtti_vptr_, rtti_own_vptr_);
        const int want_kind = rttiKind(memory, want_to, rtti_vptr_, rtti_own_vptr_);
        if (have_kind == kRttiPointer && want_kind == kRttiPointer) {
            have = have_to;
            want = want_to;
            continue;
        }
        if (level == 0 && have_kind >= 0 && have_kind <= kRttiVmi &&
            want_kind >= 0 && want_kind <= kRttiVmi) {
            // The upcast, on the pointer's value. A null pointer converts to
            // a null pointer whatever the offsets are; the walk still runs,
            // because whether the base is there at all is a question about
            // the types. (A virtual base cannot be found under a null
            // pointer -- its offset is in the object -- and reads as no
            // match here where a device would match.)
            const uint32_t object = *at;
            uint32_t found_at = object;
            int found = 0;
            findSubobject(memory, object, have_to, want_to, 0, &found_at, &found);
            if (found != 1) return 0;
            *at = object ? found_at : 0;
            return 1;
        }
        // Two type_infos that are not one object. The same name is the same
        // type kept twice -- an embedded framework's copy and the app's --
        // and anything else is two types.
        if (!named) return -1;
        return strcmp(have_name, want_name) == 0 ? 1 : 0;
    }
    return -1;
}

void LibcBridge::findSubobject(GuestMemory& memory, uint32_t node, uint32_t node_type,
                               uint32_t want, int depth, uint32_t* at,
                               int* found) const {
    if (depth > kRttiMaxDepth || !node_type || *found > 1) return;
    if (node_type == want) {
        // Twice at the same address is one subobject reached two ways, which a
        // virtual base is and which is not ambiguous; twice at two addresses
        // is what the standard casts to null.
        if (*found == 0) {
            *at = node;
            *found = 1;
        } else if (*at != node) {
            *found = 2;
        }
        // A class is never its own base, so nothing below this can match
        // again through this path.
        return;
    }
    // With the stand-ins, because this is the walk a catch by base class does
    // and std::exception's own hierarchy is records of this side's.
    const int kind = rttiKind(memory, node_type, rtti_vptr_, rtti_own_vptr_);
    if (kind == 0) return;  // __class_type_info: no bases at all
    if (kind == 1) {
        // The single base is public, non-virtual, and at offset zero -- that
        // is the whole of what this kind means.
        if (memory.regionEnd(node_type) < static_cast<uint64_t>(node_type) + kSiBase + 4)
            return;
        findSubobject(memory, node, memory.read<uint32_t>(node_type + kSiBase), want,
                      depth + 1, at, found);
        return;
    }
    if (kind != 2) return;
    if (memory.regionEnd(node_type) < static_cast<uint64_t>(node_type) + kVmiBases) return;
    const uint32_t n = memory.read<uint32_t>(node_type + kVmiBaseCount);
    if (n == 0 || n > kRttiMaxBases) return;
    if (memory.regionEnd(node_type) <
        static_cast<uint64_t>(node_type) + kVmiBases + (uint64_t)n * kVmiBaseSize)
        return;
    for (uint32_t i = 0; i < n && *found <= 1; ++i) {
        const uint32_t b = node_type + kVmiBases + i * kVmiBaseSize;
        const uint32_t base_type = memory.read<uint32_t>(b);
        const uint32_t flags = memory.read<uint32_t>(b + 4);
        // Private and protected bases are not paths a catch may take, nor a
        // cast across an object, and following one would answer a conversion
        // the language refuses. (A cast down an object is another matter, and
        // dynamicCast below is where it is decided.)
        if (!(flags & kBasePublic)) continue;
        int32_t off = static_cast<int32_t>(flags) >> kBaseOffsetShift;
        if (flags & kBaseVirtual) {
            // For a virtual base the offset is not the base's: it is where in
            // this subobject's own vtable the real offset is kept, which is
            // the only place it can be, because it depends on the most-derived
            // type and not on this one.
            if (memory.regionEnd(node) < static_cast<uint64_t>(node) + 4) continue;
            const uint32_t vt = memory.read<uint32_t>(node);
            const uint32_t slot = vt + static_cast<uint32_t>(off);
            if (!vt || memory.regionEnd(slot) < static_cast<uint64_t>(slot) + 4) continue;
            off = static_cast<int32_t>(memory.read<uint32_t>(slot));
        }
        findSubobject(memory, node + static_cast<uint32_t>(off), base_type, want,
                      depth + 1, at, found);
    }
}

namespace {
// The direct bases of the subobject of type `node_type` at `node`: where each
// is, what it is, and whether it is a public one. Nothing for a type_info
// that cannot be read, which a walk treats as a class with nothing under it.
struct RttiBase {
    uint32_t at, type;
    bool is_public;
};
void rttiBases(const GuestMemory& memory, uint32_t node, uint32_t node_type,
               const uint32_t vptr[kRttiKinds], std::vector<RttiBase>* out) {
    out->clear();
    const int kind = rttiKind(memory, node_type, vptr);
    if (kind == kRttiSi) {
        if (memory.regionEnd(node_type) < static_cast<uint64_t>(node_type) + kSiBase + 4)
            return;
        out->push_back({node, memory.read<uint32_t>(node_type + kSiBase), true});
        return;
    }
    if (kind != kRttiVmi) return;
    if (memory.regionEnd(node_type) < static_cast<uint64_t>(node_type) + kVmiBases)
        return;
    const uint32_t n = memory.read<uint32_t>(node_type + kVmiBaseCount);
    if (n == 0 || n > kRttiMaxBases) return;
    if (memory.regionEnd(node_type) <
        static_cast<uint64_t>(node_type) + kVmiBases + (uint64_t)n * kVmiBaseSize)
        return;
    for (uint32_t i = 0; i < n; ++i) {
        const uint32_t b = node_type + kVmiBases + i * kVmiBaseSize;
        const uint32_t flags = memory.read<uint32_t>(b + 4);
        int32_t off = static_cast<int32_t>(flags) >> kBaseOffsetShift;
        if (flags & kBaseVirtual) {
            // As in findSubobject: a virtual base's offset is kept in this
            // subobject's own vtable, and the record says where.
            if (memory.regionEnd(node) < static_cast<uint64_t>(node) + 4) continue;
            const uint32_t vt = memory.read<uint32_t>(node);
            const uint32_t slot = vt + static_cast<uint32_t>(off);
            if (!vt || memory.regionEnd(slot) < static_cast<uint64_t>(slot) + 4) continue;
            off = static_cast<int32_t>(memory.read<uint32_t>(slot));
        }
        out->push_back({node + static_cast<uint32_t>(off), memory.read<uint32_t>(b),
                        (flags & kBasePublic) != 0});
    }
}

// A hierarchy of virtual bases is walked once per path and not once per
// subobject, so a deep lattice costs more than it holds. No compiler's output
// has come near this many steps; numbers that do are not a hierarchy.
constexpr int kRttiMaxSteps = 1 << 16;

// Whether the subobject of type `src_type` at `src` is a public base of the
// object of type `node_type` at `node`: by address, so that of two bases of
// one type it is this one that is asked about and not either.
bool rttiPublicBaseAt(const GuestMemory& memory, uint32_t node, uint32_t node_type,
                      uint32_t src, uint32_t src_type,
                      const uint32_t vptr[kRttiKinds], int depth, int* steps) {
    if (depth > kRttiMaxDepth || !node_type || ++*steps > kRttiMaxSteps) return false;
    if (node_type == src_type) return node == src;
    std::vector<RttiBase> bases;
    rttiBases(memory, node, node_type, vptr, &bases);
    for (const RttiBase& b : bases)
        if (b.is_public &&
            rttiPublicBaseAt(memory, b.at, b.type, src, src_type, vptr, depth + 1, steps))
            return true;
    return false;
}

// What one walk of the whole object learns for a dynamic_cast: every
// subobject of the type wanted, each with whether some path to it is public
// all the way, and whether the pointer given is itself reached by such a
// path.
struct RttiCastWalk {
    struct Dst {
        uint32_t at;
        bool is_public;
    };
    std::vector<Dst> dst;
    bool src_public = false;
    int steps = 0;
};
void rttiCastWalk(const GuestMemory& memory, uint32_t node, uint32_t node_type,
                  bool is_public, uint32_t src, uint32_t src_type, uint32_t dst_type,
                  const uint32_t vptr[kRttiKinds], int depth, RttiCastWalk* w) {
    if (depth > kRttiMaxDepth || !node_type || ++w->steps > kRttiMaxSteps) return;
    // The pointer given, met from above. Nothing under it is looked at: the
    // type wanted is not found below the type cast from, or the compiler would
    // have converted the pointer itself and never called.
    if (node == src && node_type == src_type) {
        w->src_public |= is_public;
        return;
    }
    if (node_type == dst_type) {
        // The same address twice is one subobject reached two ways, as a
        // virtual base is, and it is public if either way is. Nothing under
        // it can be the type wanted again, and whether the pointer is under
        // it is asked of it afterwards.
        for (RttiCastWalk::Dst& d : w->dst)
            if (d.at == node) {
                d.is_public |= is_public;
                return;
            }
        w->dst.push_back({node, is_public});
        return;
    }
    std::vector<RttiBase> bases;
    rttiBases(memory, node, node_type, vptr, &bases);
    for (const RttiBase& b : bases)
        rttiCastWalk(memory, b.at, b.type, is_public && b.is_public, src, src_type,
                     dst_type, vptr, depth + 1, w);
}
}  // namespace

// dynamic_cast, decided as the C++ ABI's __dynamic_cast decides it, which is
// two rules and not one ([expr.dynamic.cast]/8).
//
// The first is the cast down. If the pointer given is a public base subobject
// of an object of the type wanted, and of only one such, that object is the
// answer -- and nothing is asked about how that object sits in the whole one.
// A class that keeps an interface as a private base still has its root cast to
// that interface, because the root is a public base *of the interface*; what
// is private is a step the cast never takes.
//
// The second is the cast across, asked only when the first found nothing. The
// pointer given must be a public base of the whole object, the whole object
// must have exactly one subobject of the type wanted, and that one must be
// public in it too.
//
// So the whole object is walked over every base, public or not, to find the
// subobjects of the type wanted; each is then asked whether it holds the
// pointer. The hint is the compiler's own knowledge of the two types and is
// taken at its word, as libstdc++ takes it: an offset says the source type is
// a public base of the wanted one exactly once and exactly there, so an object
// holds the pointer if and only if the pointer is that far into it; -2 says it
// is no public base at all and no object holds it; -1 (nothing known) and -3
// (a base more than once) say to go and look. What is not done is the rest of
// [class.cdtor], a cast that lands in a base still under construction.
uint32_t LibcBridge::dynamicCast(GuestMemory& memory, uint32_t src,
                                 uint32_t src_type, uint32_t dst_type,
                                 int32_t src2dst) const {
    // The most-derived object, which is where the search has to start: the
    // subobject the guest is holding knows only its own type. Both words are
    // behind the vptr, in the vtable's header.
    if (memory.regionEnd(src) < static_cast<uint64_t>(src) + 4) return 0;
    const uint32_t vptr = memory.read<uint32_t>(src);
    // Not a polymorphic object -- and dynamic_cast on one that is not is the
    // guest's error, not something to fault the host on.
    if (vptr < 8 || memory.regionEnd(vptr - 8) < static_cast<uint64_t>(vptr - 8) + 8)
        return 0;
    const int32_t to_top = static_cast<int32_t>(memory.read<uint32_t>(vptr - 8));
    const uint32_t whole_type = memory.read<uint32_t>(vptr - 4);
    const uint32_t whole = src + static_cast<uint32_t>(to_top);

    RttiCastWalk w;
    rttiCastWalk(memory, whole, whole_type, true, src, src_type, dst_type, rtti_vptr_,
                 0, &w);
    if (w.steps > kRttiMaxSteps) return 0;

    // Down: the objects of the type wanted that have the pointer as a public
    // base. Two of them is a pointer to a virtual base they share, and there
    // is no saying which was meant.
    uint32_t down = 0;
    int holders = 0;
    for (const RttiCastWalk::Dst& d : w.dst) {
        bool holds = false;
        if (src2dst >= 0) {
            holds = d.at + static_cast<uint32_t>(src2dst) == src;
        } else if (src2dst != -2) {
            int steps = 0;
            holds = rttiPublicBaseAt(memory, d.at, dst_type, src, src_type, rtti_vptr_,
                                     0, &steps);
        }
        if (holds) {
            down = d.at;
            ++holders;
        }
    }
    if (holders == 1) return down;
    if (holders > 1) return 0;

    // Across.
    if (w.src_public && w.dst.size() == 1 && w.dst[0].is_public) return w.dst[0].at;
    return 0;
}

// The other half of the deferral in the raise driver: the outer run is live
// again, so the exception that was waiting for it can be landed now.
//
// Phase two runs here rather than at the raise, over the frames that are still
// real. The chain still has the abandoned run's frames on top of it -- their
// guest code never reached its _Unwind_SjLj_Unregister, because it never
// reached anything else either -- and those are stepped over: there is no
// stack left for their cleanups to clean. Frames on this run's own stack are
// asked properly, which is what an inner @try that did not catch is owed.
void LibcBridge::dropUnwindFrames(uint32_t slice, GuestMemory& memory) {
    if (!slice) return;
    freshUnwind();
    {
        static const bool watch = getenv("IOS32_UNWINDWATCH") != nullptr;
        if (__builtin_expect(watch, 0) && sjlj_top_)
            NSLog(@"ios32: unwind: dropping frames on slice %u, top %#x on "
                  @"slice %u", slice, sjlj_top_, stackOf(sjlj_top_));
    }
    for (uint32_t steps = 0; sjlj_top_ && steps < kSjLjMaxFrames; ++steps) {
        if (stackOf(sjlj_top_) != slice) return;
        // The frame a waiting exception named as its handler, going away with
        // the run that owned it. Nothing can land it now, and leaving it
        // waiting is worse than dropping it: the slices are claimed and
        // released, so the *next* run to be given this one would answer
        // resumePendingUnwind's "is this the handler's stack" and be sent to a
        // landing pad in a frame that no longer exists. Seen once, as "guest
        // handler frame did not take the exception it claimed" on a thread
        // that had nothing to do with the raise.
        if (pending_handler_ == sjlj_top_) {
            pending_exc_ = 0;
            pending_handler_ = 0;
        }
        if (memory.regionEnd(sjlj_top_) <
            static_cast<uint64_t>(sjlj_top_) + kSjLjFrameSize) {
            // Not a frame any more. Nothing below it can be trusted either, so
            // the chain ends here rather than being followed further.
            sjlj_top_ = 0;
            return;
        }
        sjlj_top_ = memory.read<uint32_t>(sjlj_top_ + kSjLjPrev);
    }
}

bool LibcBridge::resumePendingUnwind(CpuState& cpu, GuestMemory& memory,
                                     ObjCBridge& objc, std::string* err) {
    freshUnwind();
    if (!pending_exc_) return false;
    const uint32_t handler = pending_handler_;
    const uint32_t on = stackOf(cpu.sp());
    // Not this run. Some other frame further out owns it; leave it waiting.
    if (!on || stackOf(handler) != on) return false;
    const uint32_t exc = pending_exc_;
    pending_exc_ = 0;
    pending_handler_ = 0;

    for (uint32_t fc = sjlj_top_, steps = 0; fc; ++steps) {
        if (steps >= kSjLjMaxFrames) {
            if (err) *err = "guest unwind frame list does not end";
            return false;
        }
        if (memory.regionEnd(fc) < static_cast<uint64_t>(fc) + kSjLjFrameSize) {
            if (err) *err = "guest unwind frame list ran into something that "
                            "is not a frame";
            return false;
        }
        if (stackOf(fc) == on) {
            const uint32_t action =
                kUaCleanupPhase | (fc == handler ? kUaHandlerFrame : 0);
            std::string why;
            const uint32_t code =
                sjljPersonality(memory, objc, action, exc, fc, &why);
            if (!why.empty()) {
                if (err) *err = why;
                return false;
            }
            if (code == kUrcInstallContext) {
                sjlj_top_ = fc;
                cpu.r[7] = memory.read<uint32_t>(fc + kSjLjJbufFp);
                cpu.sp() = memory.read<uint32_t>(fc + kSjLjJbufSp);
                resume_ = memory.read<uint32_t>(fc + kSjLjJbufPc) & ~1u;
                return true;
            }
            if (code != kUrcContinueUnwind) {
                if (err) {
                    char buf[128];
                    snprintf(buf, sizeof buf,
                             "guest personality routine answered %u while "
                             "landing an exception in frame %#x", code, fc);
                    *err = buf;
                }
                return false;
            }
        }
        if (fc == handler) break;
        fc = memory.read<uint32_t>(fc + kSjLjPrev);
    }
    if (err) *err = "guest handler frame did not take the exception it claimed";
    return false;
}

// ---- SQLite, the half of it a callback needs
//
// The three lambdas the SQLite block in call() is written in terms of, lifted
// out to members. Nothing about them changed. A callback SQLite makes arrives
// on a plain C function pointer with none of that block's locals in scope, and
// it has to register handles and copy values out by exactly the rules the
// straight-line calls use; two copies of those rules would be two answers to
// the question of whether a handle is still live.
uint32_t LibcBridge::sqliteKeep(std::vector<void*>& table, uint32_t base, void* p) {
    for (size_t i = 0; i < table.size(); ++i) {
        if (!table[i]) {
            table[i] = p;
            return base + static_cast<uint32_t>(i);
        }
    }
    table.push_back(p);
    return base + static_cast<uint32_t>(table.size()) - 1;
}

// ---- the guest's mirror of a libxml2 tree; see xml_to_host_ in the header
//
// The guest layouts, offset by offset, are libxml2's own structs with four-byte
// pointers: every member up to `line` is a word, and nothing in them is wider.
namespace {
constexpr uint32_t kXmlNodeSize = 60, kXmlAttrSize = 48, kXmlNsSize = 24, kXmlDocSize = 96;
const void* xmlDocOf(const void* host, LibcBridge::XmlKind kind) {
    switch (kind) {
        case LibcBridge::XmlKind::Doc: return host;
        case LibcBridge::XmlKind::Ns: return static_cast<const xmlNs*>(host)->context;
        case LibcBridge::XmlKind::Attr: return static_cast<const xmlAttr*>(host)->doc;
        default: return static_cast<const xmlNode*>(host)->doc;
    }
}
LibcBridge::XmlKind xmlKindOfNode(const xmlNode* n) {
    if (!n) return LibcBridge::XmlKind::Node;
    switch (n->type) {
        case XML_ATTRIBUTE_NODE: return LibcBridge::XmlKind::Attr;
        case XML_NAMESPACE_DECL: return LibcBridge::XmlKind::Ns;
        case XML_DOCUMENT_NODE:
        case XML_HTML_DOCUMENT_NODE: return LibcBridge::XmlKind::Doc;
        default: return LibcBridge::XmlKind::Node;
    }
}
}  // namespace

uint32_t LibcBridge::xmlString(const void* owner_doc, const unsigned char* text) {
    if (!text) return 0;
    const size_t n = strlen(reinterpret_cast<const char*>(text));
    const uint32_t at = heap_.alloc(static_cast<uint32_t>(n) + 1);
    if (!at) return 0;
    memcpy(memory_->host(at), text, n + 1);
    xml_owners_[owner_doc].blocks.push_back(at);
    return at;
}

uint32_t LibcBridge::xmlGuestOf(const void* host, XmlKind kind) {
    if (!host) return 0;
    if (auto it = xml_to_guest_.find(host); it != xml_to_guest_.end()) return it->second;
    const uint32_t size = kind == XmlKind::Doc ? kXmlDocSize : kind == XmlKind::Attr ? kXmlAttrSize
                          : kind == XmlKind::Ns ? kXmlNsSize : kXmlNodeSize;
    const uint32_t at = heap_.alloc(size);
    if (!at) return 0;
    memset(memory_->host(at), 0, size);
    xml_to_guest_[host] = at;
    xml_to_host_[at] = host;
    XmlOwner& owner = xml_owners_[xmlDocOf(host, kind)];
    owner.blocks.push_back(at);
    owner.hosts.push_back(host);
    return at;
}

void LibcBridge::xmlFill(const void* host, XmlKind kind) {
    const uint32_t g = xmlGuestOf(host, kind);
    if (!g) return;
    GuestMemory& memory = *memory_;
    auto node = [&](const xmlNode* n) { return xmlGuestOf(n, xmlKindOfNode(n)); };
    const void* doc = xmlDocOf(host, kind);
    if (kind == XmlKind::Ns) {
        auto* ns = static_cast<const xmlNs*>(host);
        memory.write<uint32_t>(g, xmlGuestOf(ns->next, XmlKind::Ns));
        memory.write<uint32_t>(g + 4, static_cast<uint32_t>(ns->type));
        memory.write<uint32_t>(g + 8, xmlString(doc, ns->href));
        memory.write<uint32_t>(g + 12, xmlString(doc, ns->prefix));
        memory.write<uint32_t>(g + 20, xmlGuestOf(ns->context, XmlKind::Doc));
        return;
    }
    if (kind == XmlKind::Doc) {
        auto* d = static_cast<const xmlDoc*>(host);
        memory.write<uint32_t>(g + 4, static_cast<uint32_t>(d->type));
        memory.write<uint32_t>(g + 8, xmlString(doc, reinterpret_cast<const unsigned char*>(d->name)));
        memory.write<uint32_t>(g + 12, node(d->children));
        memory.write<uint32_t>(g + 16, node(d->last));
        memory.write<uint32_t>(g + 32, g);
        memory.write<int32_t>(g + 36, d->compression);
        memory.write<int32_t>(g + 40, d->standalone);
        memory.write<uint32_t>(g + 44, node(reinterpret_cast<const xmlNode*>(d->intSubset)));
        memory.write<uint32_t>(g + 56, xmlString(doc, d->version));
        memory.write<uint32_t>(g + 60, xmlString(doc, d->encoding));
        memory.write<uint32_t>(g + 72, xmlString(doc, d->URL));
        memory.write<int32_t>(g + 76, d->charset);
        memory.write<int32_t>(g + 88, d->parseFlags);
        memory.write<int32_t>(g + 92, d->properties);
        return;
    }
    if (kind == XmlKind::Attr) {
        auto* at = static_cast<const xmlAttr*>(host);
        memory.write<uint32_t>(g + 4, static_cast<uint32_t>(at->type));
        memory.write<uint32_t>(g + 8, xmlString(doc, at->name));
        memory.write<uint32_t>(g + 12, node(at->children));
        memory.write<uint32_t>(g + 16, node(at->last));
        memory.write<uint32_t>(g + 20, node(at->parent));
        memory.write<uint32_t>(g + 24, xmlGuestOf(at->next, XmlKind::Attr));
        memory.write<uint32_t>(g + 28, xmlGuestOf(at->prev, XmlKind::Attr));
        memory.write<uint32_t>(g + 32, xmlGuestOf(at->doc, XmlKind::Doc));
        memory.write<uint32_t>(g + 36, xmlGuestOf(at->ns, XmlKind::Ns));
        memory.write<uint32_t>(g + 40, static_cast<uint32_t>(at->atype));
        return;
    }
    auto* n = static_cast<const xmlNode*>(host);
    // An entity reference's children are the entity's declaration and a
    // DTD's are declarations too -- structs of other shapes, which the guest
    // never walks into -- so neither is mirrored.
    const bool leaf = n->type == XML_ENTITY_REF_NODE || n->type == XML_DTD_NODE;
    memory.write<uint32_t>(g + 4, static_cast<uint32_t>(n->type));
    memory.write<uint32_t>(g + 8, xmlString(doc, n->name));
    memory.write<uint32_t>(g + 12, leaf ? 0 : node(n->children));
    memory.write<uint32_t>(g + 16, leaf ? 0 : node(n->last));
    memory.write<uint32_t>(g + 20, node(n->parent));
    memory.write<uint32_t>(g + 24, node(n->next));
    memory.write<uint32_t>(g + 28, node(n->prev));
    memory.write<uint32_t>(g + 32, xmlGuestOf(n->doc, XmlKind::Doc));
    const bool element = n->type == XML_ELEMENT_NODE;
    memory.write<uint32_t>(g + 36, element || n->type == XML_ATTRIBUTE_NODE ? xmlGuestOf(n->ns, XmlKind::Ns) : 0);
    memory.write<uint32_t>(g + 40, element ? 0 : xmlString(doc, n->content));
    memory.write<uint32_t>(g + 44, element ? xmlGuestOf(n->properties, XmlKind::Attr) : 0);
    memory.write<uint32_t>(g + 48, element ? xmlGuestOf(n->nsDef, XmlKind::Ns) : 0);
    memory.write<uint16_t>(g + 56, n->line);
    memory.write<uint16_t>(g + 58, n->extra);
}

// A node and everything under it: its attributes and their text, the
// namespaces it declares and uses, and its children, each written out.
void LibcBridge::xmlFillTree(const void* host) {
    auto* n = static_cast<const xmlNode*>(host);
    if (!n) return;
    const XmlKind kind = xmlKindOfNode(n);
    if (kind == XmlKind::Ns) { xmlFill(n, kind); return; }
    xmlFill(n, kind);
    if (kind == XmlKind::Doc) {
        for (const xmlNode* c = n->children; c; c = c->next) xmlFillTree(c);
        return;
    }
    if (n->type == XML_ELEMENT_NODE) {
        for (const xmlNs* ns = n->nsDef; ns; ns = ns->next) xmlFill(ns, XmlKind::Ns);
        if (n->ns) xmlFill(n->ns, XmlKind::Ns);
        for (const xmlAttr* at = n->properties; at; at = at->next) {
            xmlFill(at, XmlKind::Attr);
            if (at->ns) xmlFill(at->ns, XmlKind::Ns);
            for (const xmlNode* c = at->children; c; c = c->next) xmlFill(c, XmlKind::Node);
        }
    }
    if (n->type == XML_ENTITY_REF_NODE || n->type == XML_DTD_NODE) return;
    for (const xmlNode* c = n->children; c; c = c->next) xmlFillTree(c);
}

// Everything mirrored for a document, given back, and the maps forgotten.
void LibcBridge::xmlForgetDocument(const void* doc) {
    auto it = xml_owners_.find(doc);
    if (it == xml_owners_.end()) return;
    for (const void* h : it->second.hosts) {
        if (auto g = xml_to_guest_.find(h); g != xml_to_guest_.end()) {
            xml_to_host_.erase(g->second);
            xml_to_guest_.erase(g);
        }
    }
    for (uint32_t b : it->second.blocks) heap_.free(b);
    xml_owners_.erase(it);
}

uint32_t LibcBridge::sqliteCell(uint64_t key, const void* data, size_t n) {
    SqliteCell& c = sqlite_cells_[key];
    if (c.cap < n + 1) {
        uint32_t want = static_cast<uint32_t>(n + 1);
        uint32_t p = c.addr ? heap_.realloc(c.addr, want) : heap_.alloc(want);
        if (!p) return 0;
        c.addr = p;
        c.cap = want;
    }
    uint8_t* dst = heap_.memory()->host(c.addr);
    if (n) memcpy(dst, data, n);
    dst[n] = 0;
    return c.addr;
}

void LibcBridge::sqliteDropCells(uint32_t handle) {
    auto it = sqlite_cells_.lower_bound(static_cast<uint64_t>(handle) << 32);
    while (it != sqlite_cells_.end() && (it->first >> 32) == handle) {
        heap_.free(it->second.addr);
        it = sqlite_cells_.erase(it);
    }
}

// A user-defined SQL function, run in the guest.
//
// SQLite calls this from inside sqlite3_step or sqlite3_exec, which is itself
// inside a bridge call, so this is a re-entry into guest code from native code
// -- ObjCBridge::callGuest is what makes that legal, and it is the same door
// qsort's comparator goes through.
//
// What the guest is given is handles and guest addresses, because a host
// pointer is the one kind of answer it cannot use: one handle for the context,
// one for each argument, and an array of those handles in guest memory for the
// argv the signature asks for. All of it is registered on the way in and
// dropped again on the way out, which is not tidiness but the promise SQLite
// itself makes: an sqlite3_value* handed to a function is its working memory
// for the length of that call and says nothing about anything afterwards. A
// guest that stashed one and came back to it later gets nothing, rather than a
// handle onto memory SQLite has moved on from.
int LibcBridge::sqliteCollationCall(void* vfn, int n1, const void* s1, int n2, const void* s2) {
    auto* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return 0;
    LibcBridge& self = *f->self;
    GuestMemory& memory = *self.heap_.memory();
    const uint32_t l1 = n1 > 0 ? static_cast<uint32_t>(n1) : 0;
    const uint32_t l2 = n2 > 0 ? static_cast<uint32_t>(n2) : 0;
    const uint32_t a1 = self.heap_.alloc(l1 + 1), a2 = self.heap_.alloc(l2 + 1);
    int r = 0;
    if (a1 && a2) {
        if (l1) memcpy(memory.host(a1), s1, l1);
        if (l2) memcpy(memory.host(a2), s2, l2);
        uint64_t out = 0;
        std::string why;
        if (f->objc->callGuestPointer(f->fn, {f->arg, l1, a1, l2}, {a2}, &out, &why))
            r = static_cast<int32_t>(out);
        else
            NSLog(@"ios32: sqlite: a collation's compare did not run: %s", why.c_str());
    }
    if (a1) self.heap_.free(a1);
    if (a2) self.heap_.free(a2);
    return r;
}

void LibcBridge::sqliteScalarCall(void* vctx, int argc, void** argv) {
    static auto user_data =
        (void* (*)(sqlite3_context*))sqliteEntry("sqlite3_user_data");
    static auto result_error = (void (*)(sqlite3_context*, const char*, int))
        sqliteEntry("sqlite3_result_error");
    sqlite3_context* ctx = static_cast<sqlite3_context*>(vctx);
    SqliteGuestFn* f =
        user_data ? static_cast<SqliteGuestFn*>(user_data(ctx)) : nullptr;
    if (!f || !f->self || !f->objc) return;
    LibcBridge& self = *f->self;
    GuestMemory& memory = *self.heap_.memory();

    const uint32_t n = argc > 0 ? static_cast<uint32_t>(argc) : 0;
    const uint32_t ctx_h = self.sqliteKeep(self.sqlite_ctxs_, kSqliteCtxBase, ctx);
    std::vector<uint32_t> handles(n);
    for (uint32_t i = 0; i < n; ++i) {
        // Never null in practice -- SQLite's contract is that argv holds argc
        // values -- and guarded anyway, because a null put into the table would
        // read as a free slot and be handed out again as the next argument's
        // handle.
        handles[i] = argv[i] ? self.sqliteKeep(self.sqlite_values_,
                                               kSqliteValueBase, argv[i])
                             : 0;
    }
    const uint32_t argv_g = n ? self.heap_.alloc(n * 4) : 0;
    auto drop = [&] {
        if (argv_g) self.heap_.free(argv_g);
        for (uint32_t h : handles) {
            if (!h) continue;
            self.sqlite_values_[h - kSqliteValueBase] = nullptr;
            self.sqliteDropCells(h);
        }
        self.sqlite_ctxs_[ctx_h - kSqliteCtxBase] = nullptr;
        self.sqliteDropCells(ctx_h);
    };
    if (n && !argv_g) {
        drop();
        if (result_error) {
            result_error(ctx, "ios32: no guest memory for the argument list", -1);
        }
        return;
    }
    for (uint32_t i = 0; i < n; ++i) memory.write<uint32_t>(argv_g + i * 4, handles[i]);

    std::string why;
    const bool ran =
        f->objc->callGuestPointer(f->fn, {ctx_h, n, argv_g}, {}, nullptr, &why);
    drop();
    // A guest function that did not finish has set no result, and SQLite would
    // answer NULL for it -- a wrong value rather than a failure, in the middle
    // of a query whose caller has no way to tell the two apart. So the whole
    // statement fails instead, which is what an error in a user function means.
    if (!ran && result_error) {
        const std::string msg = "ios32: guest SQL function did not run: " + why;
        result_error(ctx, msg.c_str(), -1);
    }
}

// An aggregate's xFinal, entered with its context alone. The running state the
// guest kept lives in guest memory -- see sqlite3_aggregate_context, whose own
// cell on SQLite's side holds only the guest address -- and goes back to the
// guest heap here, once the guest has read it for the last time, which is
// when SQLite frees its own.
void LibcBridge::sqliteFinalCall(void* vctx) {
    static auto user_data =
        (void* (*)(sqlite3_context*))sqliteEntry("sqlite3_user_data");
    static auto agg = (void* (*)(sqlite3_context*, int))
        sqliteEntry("sqlite3_aggregate_context");
    static auto result_error = (void (*)(sqlite3_context*, const char*, int))
        sqliteEntry("sqlite3_result_error");
    sqlite3_context* ctx = static_cast<sqlite3_context*>(vctx);
    SqliteGuestFn* f =
        user_data ? static_cast<SqliteGuestFn*>(user_data(ctx)) : nullptr;
    if (!f || !f->self || !f->objc) return;
    LibcBridge& self = *f->self;
    const uint32_t ctx_h = self.sqliteKeep(self.sqlite_ctxs_, kSqliteCtxBase, ctx);
    std::string why;
    const bool ran = f->objc->callGuestPointer(f->fn_final, {ctx_h}, {}, nullptr, &why);
    self.sqlite_ctxs_[ctx_h - kSqliteCtxBase] = nullptr;
    self.sqliteDropCells(ctx_h);
    // Asked with zero bytes, SQLite answers null for a group that never
    // allocated rather than allocating now.
    if (auto* cell = agg ? static_cast<uint32_t*>(agg(ctx, 0)) : nullptr) {
        if (*cell) self.heap_.free(*cell);
        *cell = 0;
    }
    if (!ran && result_error) {
        const std::string msg = "ios32: guest SQL aggregate did not finish: " + why;
        result_error(ctx, msg.c_str(), -1);
    }
}
