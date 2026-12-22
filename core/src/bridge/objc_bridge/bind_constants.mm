// Part of core/src/bridge/objc_bridge.mm: the rune locale and the constants bound by size.
// _RuneLocale as a 32-bit process lays it out, filled from this one's.
//
// Only the three cached tables and the header before them are written. The
// range extensions and the character classes past them describe what to do
// with runes outside 0..255, and <ctype.h> reaches those through __maskrune,
// which is a real call and is bridged; nothing inline ever reads them.
void ObjCBridge::fillGuestRuneLocale(uint32_t addr) {
    const _RuneLocale& host = _DefaultRuneLocale;
    uint8_t* g = static_cast<uint8_t*>(memory_.host(addr));
    memset(g, 0, kGuestRuneLocaleSize);
    memcpy(g + kRuneMagic, host.__magic, sizeof host.__magic);
    memcpy(g + kRuneEncoding, host.__encoding, sizeof host.__encoding);
    // The two function pointers stay null: they are the hooks a locale with a
    // multibyte encoding installs, and the guest calls neither.
    const int32_t invalid = host.__invalid_rune;
    memcpy(g + kRuneInvalid, &invalid, 4);
    for (int i = 0; i < kRuneCached; ++i) {
        const uint32_t type = host.__runetype[i];
        const int32_t lower = host.__maplower[i];
        const int32_t upper = host.__mapupper[i];
        memcpy(g + kRuneType + i * 4, &type, 4);
        memcpy(g + kRuneLower + i * 4, &lower, 4);
        memcpy(g + kRuneUpper + i * 4, &upper, 4);
    }
}

// ---- framework constants whose width is not the same on both sides -------
namespace {

// Which of the four things "a different width in the guest" turns out to mean.
enum class ConstWidth {
    CGFloats,    // n of them, eight bytes each here and four each there
    Same8,       // eight on both sides, so the host's own bytes are the answer
    Same4,       // four on both sides, likewise
    // `fields` bytes, laid out the same on both sides -- a whole struct whose
    // members happen to be widths that do not differ. Checked rather than
    // assumed: each one below was compiled for armv7 and for arm64 with a
    // static assertion on its size and every member's offset, and both agreed.
    SameBytes,
    NSUInteger,  // eight here and four there, and an integer rather than a float
    // A pointer *to* the value rather than the value: the bytes behind it are
    // copied into the guest window and the guest's word gets that address.
    // `fields` is how many bytes, which the pointer itself cannot say -- see
    // CCrfc3394_iv, whose length is the other constant beside it.
    Pointee,
};

struct SizedConstant {
    const char* symbol;  // as the guest imports it, leading underscore and all
    ConstWidth width;
    uint8_t fields;      // CGFloats in the value; one for anything that is not a struct
    // The value as this host lays it out, for a constant written here rather
    // than read from the host by its name; see the two below.
    const void* written = nullptr;
};

// Constants written here rather than read from the host. Each is a value no
// header of the SDK declares, so reading it by name would be asking the host
// for what it never published -- and today's GLKit does not export the second
// at all, so a guest that imported it kept its trap. Both are values of a
// width that does not differ, written as the guest reads them. m32run
// --written-constants prints them, and the suite holds each to what it has to
// be in check_constants_no_header_declares_are_written_here.
//
// MapKit's invalid region: a centre at {-180, -180}, which is
// kCLLocationCoordinate2DInvalid, and a span of two quiet NaNs -- the
// thirty-two bytes MapKit on a Mac holds, which the check reads there. As
// bits, so that the NaNs are the same NaNs.
const uint64_t kMKCoordinateRegionInvalid[4] = {
    0xC066800000000000ull, 0xC066800000000000ull, 0x7FF8000000000000ull, 0x7FF8000000000000ull};
// GLKit's 2x2 identity. GLKMathTypes.h lays a GLKMatrix2 out as four floats,
// m00 m01 m10 m11, and GLKMatrix3GetMatrix2 of GLKMatrix3Identity -- the top
// left of the 3x3 identity, which GLKit does export -- is this.
const float kGLKMatrix2Identity[4] = {1.0f, 0.0f, 0.0f, 1.0f};

// The constants themselves.
//
// A CGFloat is eight bytes here and four in the guest, so a UIEdgeInsets is
// thirty-two bytes on this side and sixteen on that one, and copying the
// host's would give the guest four halves of four doubles. The general rules
// in bindDataSymbols answer a data symbol only when what the variable holds is
// an object, so none of these was ever claimed by one, no size was set for it,
// and each kept the trap the loader planted. That is an honest answer and not
// a useful one: six of the staged apps read UIEdgeInsetsZero, and until now
// what they got was whatever an unbound import means.
//
// Every type below was taken from clang's AST of the SDK headers -- the same
// parse tools/generate_bridges.py makes, asked for its VarDecls -- and not from the
// name, because the name cannot tell the two cases apart. UIWindowLevel,
// UIFontWeight and UIScrollViewDecelerationRate are all typedefs of CGFloat
// and narrow; NSTimeInterval and NSFoundationVersionNumber are genuine doubles
// and must not. UIAccessibilityTraits is a uint64_t and
// UIAccessibilityNotifications a uint32_t, which is the same trap the other way
// round: those are already the width they are in the guest, and narrowing one
// would be a wrong number for the opposite reason.
//
// Read out of the framework rather than written down, because most of these
// have no derivation a copy could be checked against -- UIFontWeightMedium is
// 0.23 and UIScrollViewDecelerationRateNormal is 0.998 because Apple chose
// them. A host that does not export a name binds nothing and leaves the trap
// with its name attached, which is what m32run does with the whole UIKit half:
// the harness is a Mac and has no UIKit at all.
//
// Whole families where the census named part of one. Which window level or
// which font weight an app asks for is its own choice and they fail
// identically, so listing the one name a staged app happens to import would
// leave the next app to find the rest one fault at a time.
const SizedConstant kSizedConstants[] = {
    // bindDataSymbols has a zero path of its own and CGRectZero is on it.
    // These two are the same type and are not zero, which is the whole of why
    // they were still traps.
    {"_CGRectNull", ConstWidth::CGFloats, 4},
    {"_CGRectInfinite", ConstWidth::CGFloats, 4},
    // Sixteen of them, m11 to m44: a CATransform3D is a 4x4 of CGFloat, so it
    // is 64 bytes to the guest and 128 here. The single most imported
    // constant nothing answered -- 53 of the 191 apps of the first corpus --
    // because every layer animation of the era starts from it.
    {"_CATransform3DIdentity", ConstWidth::CGFloats, 16},
    // The IPv6 addresses <netinet6/in6.h> names: sixteen bytes, the same on
    // every system that has them.
    {"_in6addr_any", ConstWidth::SameBytes, 16},
    {"_in6addr_loopback", ConstWidth::SameBytes, 16},
    {"_in6addr_linklocal_allnodes", ConstWidth::SameBytes, 16},
    {"_in6addr_linklocal_allrouters", ConstWidth::SameBytes, 16},
    {"_in6addr_linklocal_allv2routers", ConstWidth::SameBytes, 16},
    {"_in6addr_nodelocal_allnodes", ConstWidth::SameBytes, 16},
    {"_UIEdgeInsetsZero", ConstWidth::CGFloats, 4},
    {"_UIOffsetZero", ConstWidth::CGFloats, 2},
    {"_UILayoutFittingCompressedSize", ConstWidth::CGFloats, 2},
    {"_UILayoutFittingExpandedSize", ConstWidth::CGFloats, 2},
    {"_UITableViewAutomaticDimension", ConstWidth::CGFloats, 1},
    // How long a navigation bar takes to slide, which an app times its own
    // animation to. A CGFloat.
    {"_UINavigationControllerHideShowBarDuration", ConstWidth::CGFloats, 1},
    {"_UIViewNoIntrinsicMetric", ConstWidth::CGFloats, 1},
    {"_UIWindowLevelNormal", ConstWidth::CGFloats, 1},
    {"_UIWindowLevelAlert", ConstWidth::CGFloats, 1},
    {"_UIWindowLevelStatusBar", ConstWidth::CGFloats, 1},
    {"_UIScrollViewDecelerationRateNormal", ConstWidth::CGFloats, 1},
    {"_UIScrollViewDecelerationRateFast", ConstWidth::CGFloats, 1},
    {"_UIFontWeightUltraLight", ConstWidth::CGFloats, 1},
    {"_UIFontWeightThin", ConstWidth::CGFloats, 1},
    {"_UIFontWeightLight", ConstWidth::CGFloats, 1},
    {"_UIFontWeightRegular", ConstWidth::CGFloats, 1},
    {"_UIFontWeightMedium", ConstWidth::CGFloats, 1},
    {"_UIFontWeightSemibold", ConstWidth::CGFloats, 1},
    {"_UIFontWeightBold", ConstWidth::CGFloats, 1},
    {"_UIFontWeightHeavy", ConstWidth::CGFloats, 1},
    {"_UIFontWeightBlack", ConstWidth::CGFloats, 1},
    // Eight bytes on both sides. Listed rather than left out because being the
    // same width is not the same as being answered: nothing above claimed
    // these, so every one of them was an import trap too, and
    // NSFoundationVersionNumber is the first thing a library of this era reads
    // to decide which of two code paths it is allowed to take.
    // RFC 3394's fixed initialisation vector and its length, which
    // CCSymmetricKeyWrap's caller passes straight back in. The vector is a
    // pointer to eight bytes and the length is the other constant, so the two
    // have to agree -- they are written as one pair here for that reason.
    // A CMTime is twenty-four bytes on both sides: an int64 value, an int32
    // timescale, a uint32 of flags and an int64 epoch, and the alignment that
    // decides where they sit is the same for armv7 and arm64. Five of these
    // are the sentinels a media app compares against, and every one of them
    // was an import trap -- one staged app reads three, and five read
    // kCMTimeZero.
    {"_kCMTimeZero", ConstWidth::SameBytes, 24},
    {"_kCMTimeInvalid", ConstWidth::SameBytes, 24},
    {"_kCMTimeIndefinite", ConstWidth::SameBytes, 24},
    {"_kCMTimePositiveInfinity", ConstWidth::SameBytes, 24},
    {"_kCMTimeNegativeInfinity", ConstWidth::SameBytes, 24},
    // Made of CMTimes, and so the same bytes too: a range is two of them, the
    // timing of a sample three, a mapping two ranges.
    // GLKit's identities, floats on both sides; the 2x2 one written above.
    {"_GLKMatrix4Identity", ConstWidth::SameBytes, 64},
    {"_GLKMatrix3Identity", ConstWidth::SameBytes, 36},
    {"_GLKMatrix2Identity", ConstWidth::SameBytes, 16, kGLKMatrix2Identity},
    {"_GLKQuaternionIdentity", ConstWidth::SameBytes, 16},
    {"_kCMTimeRangeZero", ConstWidth::SameBytes, 48},
    {"_kCMTimeRangeInvalid", ConstWidth::SameBytes, 48},
    {"_kCMTimingInfoInvalid", ConstWidth::SameBytes, 72},
    {"_kCMTimeMappingInvalid", ConstWidth::SameBytes, 96},
    // Two doubles, and CLLocationDegrees is a double on both sides -- unlike
    // CGFloat, which is the trap this list exists for.
    {"_kCLLocationCoordinate2DInvalid", ConstWidth::SameBytes, 16},
    // A CFTimeInterval, the begin time that means "now" to a layer the
    // player's timeline drives; and a CIFormat, an int.
    {"_AVCoreAnimationBeginTimeAtZero", ConstWidth::Same8, 1},
    // A task's priority is a float on both sides; the 1904 epoch's offset a
    // CFTimeInterval; MapKit's invalid region four doubles, written above.
    {"_NSURLSessionTaskPriorityDefault", ConstWidth::Same4, 1},
    {"_NSURLSessionTaskPriorityHigh", ConstWidth::Same4, 1},
    {"_NSURLSessionTaskPriorityLow", ConstWidth::Same4, 1},
    // The speech rates an utterance may be given, floats on both sides; one
    // app clamps its rate between the first two.
    {"_AVSpeechUtteranceMinimumSpeechRate", ConstWidth::Same4, 1},
    {"_AVSpeechUtteranceMaximumSpeechRate", ConstWidth::Same4, 1},
    {"_AVSpeechUtteranceDefaultSpeechRate", ConstWidth::Same4, 1},
    {"_kCFAbsoluteTimeIntervalSince1904", ConstWidth::Same8, 1},
    {"_MKCoordinateRegionInvalid", ConstWidth::SameBytes, 32, kMKCoordinateRegionInvalid},
    {"_kCIFormatBGRA8", ConstWidth::Same4, 1},
    // Eight bytes of MIG's own byte-order record, which every generated Mach
    // RPC stub copies into its request. Chars throughout, so nothing about it
    // can differ.
    {"_NDR_record", ConstWidth::SameBytes, 8},
    // A double, and the first thing a library of this era reads to find out
    // which OS it is on.
    {"_kCFCoreFoundationVersionNumber", ConstWidth::Same8, 1},
    // A plain int on both sides.
    {"_kCFStreamErrorDomainHTTP", ConstWidth::Same4, 1},
    // The rest of CFNetwork's error domains, which a caller compares a
    // CFStreamError's domain against. SInt32s, the same numbers here.
    {"_kCFStreamErrorDomainFTP", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainMach", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainNetDB", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainNetServices", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainSOCKS", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainSSL", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainSystemConfiguration", ConstWidth::Same4, 1},
    {"_kCFStreamErrorDomainWinSock", ConstWidth::Same4, 1},
    {"_CCrfc3394_iv", ConstWidth::Pointee, 8},
    {"_CCrfc3394_ivLen", ConstWidth::NSUInteger, 1},
    {"_NSFoundationVersionNumber", ConstWidth::Same8, 1},
    {"_NSURLSessionTransferSizeUnknown", ConstWidth::Same8, 1},
    {"_UIApplicationBackgroundFetchIntervalMinimum", ConstWidth::Same8, 1},
    {"_UIApplicationBackgroundFetchIntervalNever", ConstWidth::Same8, 1},
    // A trait is a bit in a uint64_t and an app ORs several together, so a
    // trap among them faults in the middle of an expression rather than at the
    // property that wanted them.
    {"_UIAccessibilityTraitNone", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitButton", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitLink", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitHeader", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitSearchField", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitImage", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitSelected", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitPlaysSound", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitKeyboardKey", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitStaticText", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitSummaryElement", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitNotEnabled", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitUpdatesFrequently", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitStartsMediaSession", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitAdjustable", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitAllowsDirectInteraction", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitCausesPageTurn", ConstWidth::Same8, 1},
    {"_UIAccessibilityTraitTabBar", ConstWidth::Same8, 1},
    // Four on both sides, and the reason they are here at all: each of these
    // ends in the same six letters as every NSString notification name in
    // Foundation, and is a uint32_t. See byConvention, which was written for
    // exactly this and rejects them by reading what the variable holds.
    {"_UIAccessibilityAnnouncementNotification", ConstWidth::Same4, 1},
    {"_UIAccessibilityScreenChangedNotification", ConstWidth::Same4, 1},
    {"_UIAccessibilityLayoutChangedNotification", ConstWidth::Same4, 1},
    {"_UIAccessibilityPageScrolledNotification", ConstWidth::Same4, 1},
    {"_UIAccessibilityPauseAssistiveTechnologyNotification", ConstWidth::Same4, 1},
    {"_UIAccessibilityResumeAssistiveTechnologyNotification", ConstWidth::Same4, 1},
    // The one NSUInteger. Nine of the staged apps import it, and it is not
    // what its name suggests: measured through dlsym on the simulator,
    // UIBackgroundTaskInvalid is 0 and not NSUIntegerMax, so the truncation
    // below is exact rather than merely adequate. It would be exact for the
    // sentinel too -- the low half of an all-ones word is the guest's own
    // NSUIntegerMax -- and there is no third kind of value in this class.
    {"_UIBackgroundTaskInvalid", ConstWidth::NSUInteger, 1},
};

// One CGFloat as the guest holds it.
//
// A cast is right for every value that means the same thing on both sides, and
// wrong for the ones that do not. CGFLOAT_MAX is DBL_MAX here and FLT_MAX
// there -- CGBase.h picks between them on __LP64__, and it is the same header
// the guest's compiler read -- so a constant written in terms of CGFLOAT_MAX
// is a different number on each side and casting it carries the wrong one
// across.
//
// CGRectInfinite is that constant. Read through dlsym on the simulator, this
// host's copy is exactly {{-DBL_MAX/2, -DBL_MAX/2}, {DBL_MAX, DBL_MAX}}, and
// casting those four to float gives four infinities: not a very large
// rectangle but one whose width is inf, whose far edge is therefore NaN, and
// which every CGRectContainsPoint against answers no. Scaling by the ratio of
// the two CGFLOAT_MAXes gives ±FLT_MAX/2 and FLT_MAX instead, and
// CGRectGetMaxX of that is still a number.
//
// That the 32-bit framework held precisely those four is a derivation and not
// a measurement -- there is no armv7 CoreGraphics left to ask -- but it is the
// only value the arithmetic works for, which is the same reason the 64-bit one
// is halved. And the two candidates are not equally bad: a factor-of-two
// difference in an already unusable rectangle is a rounding error beside an
// infinity, which is not a number at all.
//
// An infinity is passed through untouched, because it is an infinity on both
// sides: CGRectNull's origin is {INFINITY, INFINITY} and has to arrive as one.
float narrowCGFloat(double v) {
    if (!std::isfinite(v) || std::fabs(v) <= FLT_MAX) return static_cast<float>(v);
    const double scaled = v / DBL_MAX * FLT_MAX;
    // Nothing in the SDK is a CGFloat that large for any reason other than
    // CGFLOAT_MAX, but a value that was would come back from the line above
    // larger still, and handing the guest an infinity is the one answer worse
    // than the cast this replaces.
    if (!(std::fabs(scaled) <= FLT_MAX)) return v < 0 ? -FLT_MAX : FLT_MAX;
    return static_cast<float>(scaled);
}

}  // namespace

std::string ObjCBridge::writtenSizedConstant(const std::string& symbol) {
    for (const SizedConstant& e : kSizedConstants) {
        if (symbol != e.symbol || !e.written) continue;
        const size_t size = e.width == ConstWidth::CGFloats    ? 8u * e.fields
                            : e.width == ConstWidth::SameBytes ? e.fields
                            : e.width == ConstWidth::Same4     ? 4u
                                                               : 8u;
        return std::string(static_cast<const char*>(e.written), size);
    }
    return {};
}

uint32_t ObjCBridge::bindSizedConstant(const std::string& symbol,
                                       const void* host) {
    const SizedConstant* c = nullptr;
    for (const SizedConstant& e : kSizedConstants) {
        if (symbol == e.symbol) c = &e;
    }
    if (!c) return 0;
    // One written here is never asked of the host. For the rest, dlsym answers
    // with the variable's address, which is where the value is: these are the
    // value itself and not a pointer to one.
    if (!host) host = c->written;
    if (!host) host = dlsym(RTLD_DEFAULT, c->symbol + 1);
    if (!host) return 0;  // no such framework here; leave the trap and its name

    const uint32_t size = c->width == ConstWidth::CGFloats  ? 4u * c->fields
                          : c->width == ConstWidth::SameBytes ? c->fields
                          : c->width == ConstWidth::Same8     ? 8u
                                                             : 4u;
    const uint32_t addr = allocGuest(size);
    if (!addr) return 0;
    uint8_t* g = static_cast<uint8_t*>(memory_.host(addr));
    memset(g, 0, size);
    const uint8_t* from = static_cast<const uint8_t*>(host);
    switch (c->width) {
        case ConstWidth::CGFloats:
            for (uint8_t i = 0; i < c->fields; ++i) {
                double d;
                memcpy(&d, from + i * 8, 8);
                const float narrow = narrowCGFloat(d);
                memcpy(g + i * 4, &narrow, 4);
            }
            break;
        case ConstWidth::Same8: memcpy(g, from, 8); break;
        case ConstWidth::Same4: memcpy(g, from, 4); break;
        case ConstWidth::SameBytes: memcpy(g, from, c->fields); break;
        case ConstWidth::NSUInteger: {
            unsigned long wide;
            memcpy(&wide, from, sizeof wide);
            const uint32_t narrow = static_cast<uint32_t>(wide);
            memcpy(g, &narrow, 4);
            break;
        }
        case ConstWidth::Pointee: {
            const void* target = nullptr;
            memcpy(&target, from, sizeof target);
            // A null pointer stays null, the same way it does above for an
            // object: what the guest reads is what the host holds.
            if (!target) break;
            const uint32_t at = allocGuest(c->fields);
            if (!at) return 0;
            memcpy(memory_.host(at), target, c->fields);
            memcpy(g, &at, 4);
            break;
        }
    }
    return addr;
}

// ---- the C++ runtime objects this side supplies ------------------------
//
// An app that throws std::runtime_error imports the constructor and nothing
// else: the vtable and the type_info are named only inside the library's own
// constructor, so they are the library's to provide and the library is this
// side. That makes these three things one piece of work -- a class whose
// objects have a vptr the guest dispatches what() through, a type_info the
// guest's catch tables name, and the constructor that ties them together.
//
// Both C++ libraries put this hierarchy in the plain `std` namespace rather
// than in a versioned one, which is why the same records serve a libc++ guest
// (by way of libc++abi) and a libstdc++ one: the classes are ABI with each
// other on purpose.
namespace {
// A vtable for a class whose virtuals are, in declaration order, the
// destructor and what(). The Itanium ABI gives a destructor two consecutive
// slots -- the complete-object one and the deleting one -- so the table is
// offset-to-top, type_info, ~T, ~T-and-delete, what, and the vptr the objects
// carry is eight bytes into it. Nothing here is a choice: the ABI fixes the
// order and std::exception's declaration fixes which functions are in it.
constexpr uint32_t kCxxVtableSize = 20;
constexpr uint32_t kCxxVptrOffset = 8;
struct CxxRuntimeClass {
    const char* type_info;
    const char* vtable;
    // The type_info's own __name, which is the mangled name with the __ZTI
    // stripped off. Compared by address between two type_infos of the same
    // type, and these are the only copies in the process, so the address is
    // enough -- but a debugger and a demangler both read it as text.
    const char* name;
    const char* base;
    const char* dtor;
    const char* deleting_dtor;
    const char* what;
};
constexpr CxxRuntimeClass kCxxClasses[] = {
    {"__ZTISt9exception", "__ZTVSt9exception", "St9exception", nullptr,
     "__ZNSt9exceptionD1Ev", "__ZNSt9exceptionD0Ev", "__ZNKSt9exception4whatEv"},
    // std::nested_exception: a polymorphic class with no base, whose table has
    // only the two destructors -- the third slot this shape writes is never
    // reached, and holds exception's what() so that it is not an empty word.
    // A guest can construct one.
    {"__ZTISt16nested_exception", "__ZTVSt16nested_exception", "St16nested_exception", nullptr,
     "__ZNSt16nested_exceptionD1Ev", "__ZNSt16nested_exceptionD0Ev", "__ZNKSt9exception4whatEv"},
    {"__ZTISt9bad_alloc", "__ZTVSt9bad_alloc", "St9bad_alloc", "__ZTISt9exception",
     "__ZNSt9bad_allocD1Ev", "__ZNSt9bad_allocD0Ev", "__ZNKSt9bad_alloc4whatEv"},
    {"__ZTISt13runtime_error", "__ZTVSt13runtime_error", "St13runtime_error",
     "__ZTISt9exception", "__ZNSt13runtime_errorD1Ev", "__ZNSt13runtime_errorD0Ev",
     "__ZNKSt13runtime_error4whatEv"},
    {"__ZTISt11logic_error", "__ZTVSt11logic_error", "St11logic_error",
     "__ZTISt9exception", "__ZNSt11logic_errorD1Ev", "__ZNSt11logic_errorD0Ev",
     "__ZNKSt11logic_error4whatEv"},
    {"__ZTISt12out_of_range", "__ZTVSt12out_of_range", "St12out_of_range",
     "__ZTISt11logic_error", "__ZNSt12out_of_rangeD1Ev", "__ZNSt12out_of_rangeD0Ev",
     "__ZNKSt12out_of_range4whatEv"},
    // The rest of <exception>, <typeinfo> and <stdexcept>. The ones with a
    // message keep their base's what(), which is the slot both libraries
    // leave them; the three without one answer a fixed string.
    {"__ZTISt8bad_cast", "__ZTVSt8bad_cast", "St8bad_cast", "__ZTISt9exception",
     "__ZNSt8bad_castD1Ev", "__ZNSt8bad_castD0Ev", "__ZNKSt8bad_cast4whatEv"},
    {"__ZTISt10bad_typeid", "__ZTVSt10bad_typeid", "St10bad_typeid", "__ZTISt9exception",
     "__ZNSt10bad_typeidD1Ev", "__ZNSt10bad_typeidD0Ev", "__ZNKSt10bad_typeid4whatEv"},
    {"__ZTISt13bad_exception", "__ZTVSt13bad_exception", "St13bad_exception",
     "__ZTISt9exception", "__ZNSt13bad_exceptionD1Ev", "__ZNSt13bad_exceptionD0Ev",
     "__ZNKSt13bad_exception4whatEv"},
    {"__ZTISt16invalid_argument", "__ZTVSt16invalid_argument", "St16invalid_argument",
     "__ZTISt11logic_error", "__ZNSt16invalid_argumentD1Ev", "__ZNSt16invalid_argumentD0Ev",
     "__ZNKSt11logic_error4whatEv"},
    {"__ZTISt12length_error", "__ZTVSt12length_error", "St12length_error",
     "__ZTISt11logic_error", "__ZNSt12length_errorD1Ev", "__ZNSt12length_errorD0Ev",
     "__ZNKSt11logic_error4whatEv"},
    {"__ZTISt12domain_error", "__ZTVSt12domain_error", "St12domain_error",
     "__ZTISt11logic_error", "__ZNSt12domain_errorD1Ev", "__ZNSt12domain_errorD0Ev",
     "__ZNKSt11logic_error4whatEv"},
    {"__ZTISt11range_error", "__ZTVSt11range_error", "St11range_error",
     "__ZTISt13runtime_error", "__ZNSt11range_errorD1Ev", "__ZNSt11range_errorD0Ev",
     "__ZNKSt13runtime_error4whatEv"},
    {"__ZTISt14overflow_error", "__ZTVSt14overflow_error", "St14overflow_error",
     "__ZTISt13runtime_error", "__ZNSt14overflow_errorD1Ev", "__ZNSt14overflow_errorD0Ev",
     "__ZNKSt13runtime_error4whatEv"},
    {"__ZTISt15underflow_error", "__ZTVSt15underflow_error", "St15underflow_error",
     "__ZTISt13runtime_error", "__ZNSt15underflow_errorD1Ev", "__ZNSt15underflow_errorD0Ev",
     "__ZNKSt13runtime_error4whatEv"},
    // What a libstdc++ stream throws when its exception mask says to. It
    // derives from exception directly in GCC 4.2 and keeps its message as a
    // std::string, so it is the same eight bytes as runtime_error.
    {"__ZTINSt8ios_base7failureE", "__ZTVNSt8ios_base7failureE", "NSt8ios_base7failureE",
     "__ZTISt9exception", "__ZNSt8ios_base7failureD1Ev", "__ZNSt8ios_base7failureD0Ev",
     "__ZNKSt8ios_base7failure4whatEv"},
    // libc++'s own, in its versioned namespace over the shared std ones:
    // system_error and regex_error are runtime_errors, future_error a
    // logic_error, ios_base::failure a system_error, and all four keep their
    // base's what(). bad_weak_ptr is a bare exception with a fixed message.
    {"__ZTINSt3__112system_errorE", "__ZTVNSt3__112system_errorE", "NSt3__112system_errorE",
     "__ZTISt13runtime_error", "__ZNSt3__112system_errorD1Ev", "__ZNSt3__112system_errorD0Ev",
     "__ZNKSt13runtime_error4whatEv"},
    {"__ZTINSt3__18ios_base7failureE", "__ZTVNSt3__18ios_base7failureE", "NSt3__18ios_base7failureE",
     "__ZTINSt3__112system_errorE", "__ZNSt3__18ios_base7failureD1Ev",
     "__ZNSt3__18ios_base7failureD0Ev", "__ZNKSt13runtime_error4whatEv"},
    {"__ZTINSt3__112future_errorE", "__ZTVNSt3__112future_errorE", "NSt3__112future_errorE",
     "__ZTISt11logic_error", "__ZNSt3__112future_errorD1Ev", "__ZNSt3__112future_errorD0Ev",
     "__ZNKSt11logic_error4whatEv"},
    {"__ZTINSt3__111regex_errorE", "__ZTVNSt3__111regex_errorE", "NSt3__111regex_errorE",
     "__ZTISt13runtime_error", "__ZNSt3__111regex_errorD1Ev", "__ZNSt3__111regex_errorD0Ev",
     "__ZNKSt13runtime_error4whatEv"},
    {"__ZTINSt3__112bad_weak_ptrE", "__ZTVNSt3__112bad_weak_ptrE", "NSt3__112bad_weak_ptrE",
     "__ZTISt9exception", "__ZNSt3__112bad_weak_ptrD1Ev", "__ZNSt3__112bad_weak_ptrD0Ev",
     "__ZNKSt3__112bad_weak_ptr4whatEv"},
};
// The type_infos that are not classes. A fundamental one is a vptr and a name;
// a pointer one adds the qualifiers and what it points at. A guest may throw
// and catch an int, a bool and several kinds of pointer-to-const, and the
// compiler emits the record whether or not the catch is ever reached -- so
// these arrive as imports even for an app that never raises anything.
//
// The pointees are here so that the pointer records are whole: a thrown
// pointer caught as another pointer type is decided down the pointee chain
// (cxxPointerCatch), and `void*` is known by its pointee's name.
struct CxxRuntimeType {
    const char* type_info;
    const char* name;
    const char* pointee;
};
