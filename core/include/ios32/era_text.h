// What iOS 9's Foundation wrote where today's writes something else.
//
// The guest asks the host's Foundation for text -- a data's description, a
// number in a locale, a date in a style, the class of an object, a real in
// JSON, a point in braces -- and some of what comes back is spelt the way a
// framework of 2026 spells it. Each function here is one spelling put back
// to the one an iPhone 5 on iOS 9.0.2 answered with, measured by
// tools/devprobe (the fw.foundation, fw.formatters and fw.defaults lines).
// What is put back is only what a fixed rewrite reaches: ICU's data of today
// (" at " in a medium date and time, "Greenwich Mean Time" for zzzz) is the
// host's and stays. See docs/bridge.md, "Foundation's text, as iOS 9 wrote it".
//
// Implemented in core/src/bridge/objc_bridge/era_foundation_text.mm; the
// geometry helper is asked from cg_bridge as well.
#pragma once

#include <cstddef>
#include <string>

#ifdef __OBJC__
@class NSString;
#else
typedef struct objc_object NSString;
#endif

namespace ios32 {

// A CGFloat as iOS 9's NSStringFromCGPoint and its kin wrote it: "%.*g" at
// FLT_DIG + 2, eight digits, because the guest's CGFloat is a float. Today's
// 64-bit one writes seventeen, and a point of 0.1 came back
// "0.10000000149011612".
std::string eraCGFloatText(double v);

// A number in a locale, with today's narrow no-break space (U+202F, CLDR 34
// on: the French and other grouping separators) put back to the no-break
// space (U+00A0) iOS 9 grouped with. Nil for nil.
NSString* eraNumberText(NSString* s);

// A date or a date pattern, with today's narrow no-break space before AM and
// PM (U+202F, CLDR 42 on) put back to the plain space iOS 9 wrote. Nil for
// nil.
NSString* eraDateText(NSString* s);

// Bytes as iOS 9's -[NSData description] wrote them: "<", two hex digits a
// byte, a space after every fourth, ">" -- every byte, however many. Today's
// is "{length = 5, bytes = 0x0102030405}", with the middle of a long one left
// out.
NSString* eraBytesText(const void* bytes, size_t length);

// The name iOS 9 gave the class of an object the guest is asked about, where
// today's class has a name iOS 9 never had (NSTaggedPointerString,
// __NSSingleObjectArrayI, __NSTaggedDate, ...) or is a stand-in of this
// side's (Ios32UserDefaults); null for every other name. See
// ObjCBridge::guestVisibleClassName.
const char* eraClassName(const char* host_name);

}  // namespace ios32
