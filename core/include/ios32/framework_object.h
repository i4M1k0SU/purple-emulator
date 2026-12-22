// Whether a log line may ask an object about itself.
//
// A diagnostic is this side's own question; the guest never asked it. Sent to
// an object of the guest's, it runs the guest's code at a moment the guest did
// not choose -- or raises, where the guest's class sits below one of
// Foundation's abstract clusters and implements only what the guest itself
// uses. A guest's connection delegate can be a class of its own below NSData
// with no -length. The line that says how many bytes reached a connection's
// delegate looked for the first NSData among the callback's arguments, found
// self, asked it its -length, and Foundation raised "-length only defined for
// abstract class" out of connection:didReceiveData: -- so such a guest died at
// its first download, of a question nobody but the log had asked.
//
// So a line asks only an object that is a framework's, through methods that
// are the framework's (frameworkObjectToAsk):
//
//  - every class from the object's own up to the root comes from an image.
//    class_getImageName answers null for a class made at run time, and the
//    bridge makes every class of the guest's that way, in memory no image
//    holds: objc_allocateClassPair, or objc_initializeClassPair into a region
//    of its own where the guest carries Swift (allocateClassPairAsRegistered).
//    So is a class KVO makes below one of them, and a class an earlier session
//    in this process made, which the running bridge's own tables no longer
//    list. Nothing answers the runtime's image question for the guest: the
//    bridge takes a guest's objc_setHook_getImageName and installs nothing. A
//    stand-in this side makes at run time is refused with them, which costs a
//    line its detail and nothing else.
//  - one of them is `kind`, found by walking the chain rather than by
//    -isKindOfClass:, which is itself a send.
//  - each selector the line will send is answered, for that class, by a
//    method that lies in an image and is not the runtime's forwarding. A guest
//    category or exchange on a framework class puts a trampoline in the
//    framework method's place, and a trampoline is code made at run time:
//    libffi's closures and libobjc's block implementations are pages remapped
//    from a template, in no image. _objc_msgForward is in libobjc's image, and
//    a method a guest pointed at it -- the way a hooking library routes a
//    selector to its own -forwardInvocation: -- is the guest's all the same.
//    The method is read from the classes' own lists, which resolves nothing,
//    initialises nothing and sends nothing.
//
// That is the rule for one of Foundation's abstract clusters -- NSData,
// NSString, NSArray, NSDictionary -- whose methods a class below it has to
// implement for itself. For a concrete class whose methods for what a line
// asks only read the object's own storage -- NSException's name and reason,
// NSError's domain, code and user info, a URL request's URL, method and
// headers, a response's status -- frameworkMethodsOfKind also takes a class of
// the guest's below it, so long as the method that answers each question is
// still a framework class's: a guest's exception that overrides nothing still
// says what it was raised with.
//
// What is refused can still be named: object_getClassName sends nothing.
//
// The bridge's log lines (core/src/bridge) go through this, and so do the host
// side's own diagnostics: core/host/guest_runtime's view and window dumps, its
// orientation lines and the report of an uncaught exception.
//
// Measured, not assumed: check_a_log_line_asks_only_a_frameworks_object
// compiles this against a class below NSData made both ways the bridge makes
// one, a guest's NSException and URL request that override nothing and one
// that overrides -reason, a framework method replaced by a libffi closure, by
// a block and by _objc_msgForward, and the framework's own objects; and
// check_the_view_dump_asks_a_guests_view_nothing runs the host's view dump and
// uncaught report, with objectOfKind and exceptionForTheLog, against classes of
// the guest's that write down every message they are sent.
#pragma once

#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <ptrauth.h>

#include <cstdlib>
#include <initializer_list>
#include <mutex>
#include <string>
#include <unordered_map>

namespace ios32 {

// The implementation a send of `sel` to an instance of `cls` reaches, read off
// the method lists of the class and those above it in the order the runtime
// searches them -- a category's methods ahead of the class's own -- or null
// where none of them has it. `holder`, where given, is told the class whose
// list it was found in.
inline IMP listedImplementation(Class cls, SEL sel, Class* holder = nullptr) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Method* methods = class_copyMethodList(c, &n);
        IMP found = nullptr;
        for (unsigned i = 0; i < n && !found; ++i) {
            if (method_getName(methods[i]) == sel) found = method_getImplementation(methods[i]);
        }
        free(methods);
        if (found) {
            if (holder) *holder = c;
            return found;
        }
    }
    if (holder) *holder = nil;
    return nullptr;
}

// Whether code lies in an image the process loaded.
//
// Remembered per address, because dladdr walks the images and costs a fifth
// of a millisecond, and a failed request's line asks it a dozen times. Both
// answers are kept: an address in an image stays one -- framework images
// never unload -- and an address that was none and is later some image's code
// would only be refused, which costs a line its detail.
inline bool codeInAnImage(const void* code) {
    if (!code) return false;
    const void* at = ptrauth_strip(code, ptrauth_key_function_pointer);
    static std::mutex seen_mutex;
    static auto* const seen = new std::unordered_map<const void*, bool>();
    {
        std::lock_guard<std::mutex> held(seen_mutex);
        auto it = seen->find(at);
        if (it != seen->end()) return it->second;
    }
    Dl_info info;
    const bool in = dladdr(at, &info) != 0 && info.dli_fname != nullptr;
    std::lock_guard<std::mutex> held(seen_mutex);
    seen->emplace(at, in);
    return in;
}

// Whether an implementation is the runtime's forwarding: _objc_msgForward, or
// its _stret twin where the architecture has one (arm64 has not).
inline bool isForwarding(IMP imp) {
    static const void* const forward = ptrauth_strip(
        reinterpret_cast<const void*>(&_objc_msgForward), ptrauth_key_function_pointer);
    static const void* const forward_stret = [] {
        void* f = dlsym(RTLD_DEFAULT, "_objc_msgForward_stret");
        return f ? ptrauth_strip(static_cast<const void*>(f), ptrauth_key_function_pointer)
                 : nullptr;
    }();
    const void* at =
        ptrauth_strip(reinterpret_cast<const void*>(imp), ptrauth_key_function_pointer);
    return at && (at == forward || at == forward_stret);
}

// Whether an implementation is a framework's code: in an image, and not the
// forwarding a guest can point a method at.
inline bool frameworkCode(IMP imp) {
    return imp && !isForwarding(imp) && codeInAnImage(reinterpret_cast<const void*>(imp));
}

// Whether `obj` is a `kind`, found by walking its class chain rather than by
// -isKindOfClass:, which is itself a send: a guest's class may answer it with
// its own code -- a proxy answers for what it stands for -- and a line that
// only wants to know which branch to take has asked the guest a question.
// Never true of nil.
inline bool objectOfKind(id obj, Class kind) {
    if (!obj || !kind) return false;
    for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) {
        if (c == kind) return true;
    }
    return false;
}

// Whether a log line may send `obj` each of `asked`: see the top of the file.
// Never true of a class object, nor of nil.
inline bool frameworkObjectToAsk(id obj, Class kind, std::initializer_list<SEL> asked) {
    if (!obj || !kind) return false;
    Class cls = object_getClass(obj);
    if (!cls || class_isMetaClass(cls)) return false;
    bool of_kind = false;
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        if (!class_getImageName(c)) return false;
        if (c == kind) of_kind = true;
    }
    if (!of_kind) return false;
    for (SEL sel : asked) {
        if (!frameworkCode(listedImplementation(cls, sel))) return false;
    }
    return true;
}

// Whether a log line may send `obj` each of `asked`, where `kind` is a
// concrete class whose methods for them only read the object's own storage:
// `obj` is a `kind`, of a framework's class or of the guest's below it, and the
// method that answers each question is defined on a class from an image and is
// a framework's code. Where it is defined, rather than whether it is `kind`'s
// own IMP: what decides whether the guest's code answers is whose list the
// method is in, and a framework is free to answer for itself in a class of its
// own below `kind`. Never for an abstract cluster, where the method a guest's
// class inherits is the abstract one that raises -- NSData's own -length is
// defined on NSData and lies in Foundation like any other; frameworkObjectToAsk
// is the rule there. Never true of a class object, nor of nil.
inline bool frameworkMethodsOfKind(id obj, Class kind, std::initializer_list<SEL> asked) {
    if (!obj || !kind || !class_getImageName(kind)) return false;
    Class cls = object_getClass(obj);
    if (!cls || class_isMetaClass(cls)) return false;
    bool of_kind = false;
    for (Class c = cls; c && !of_kind; c = class_getSuperclass(c)) of_kind = c == kind;
    if (!of_kind) return false;
    for (SEL sel : asked) {
        Class holder = nil;
        const IMP imp = listedImplementation(cls, sel, &holder);
        if (!holder || !class_getImageName(holder) || !frameworkCode(imp)) return false;
    }
    return true;
}

}  // namespace ios32

#ifdef __OBJC__
#import <Foundation/Foundation.h>

namespace ios32 {

// Whether a line may write `obj` with %@ as a string: a framework's NSString
// whose -description is the framework's, and whose -length and
// -getCharacters:range: are, which is how the formatter reads a string's
// characters.
inline bool frameworkStringToWrite(id obj) {
    return frameworkObjectToAsk(obj, [NSString class],
                                {@selector(description), @selector(length),
                                 @selector(getCharacters:range:)});
}

// What a line writes with %@ for an object that may be the guest's: the object
// itself where it is a framework's `kind` whose -description is the
// framework's -- a string as frameworkStringToWrite has it -- and otherwise
// "a <class>", named without a send. Nil for nil, so that `?:` still supplies
// a line's word for nothing.
inline id forTheLog(id obj, Class kind) {
    if (!obj) return nil;
    const bool asked = [kind isSubclassOfClass:[NSString class]]
                           ? frameworkStringToWrite(obj) &&
                                 frameworkObjectToAsk(obj, kind, {})
                           : frameworkObjectToAsk(obj, kind, {@selector(description)});
    if (asked) return obj;
    return [NSString stringWithFormat:@"a %s", object_getClassName(obj)];
}

// A string's UTF-8 for a report written as a C string, where it is a
// framework's string whose -UTF8String is the framework's; null otherwise.
inline const char* frameworkUTF8(id obj) {
    return frameworkObjectToAsk(obj, [NSString class], {@selector(UTF8String)})
               ? [(NSString*)obj UTF8String]
               : nullptr;
}

// What a line says a caught exception was raised with: its reason, or its name
// where it has none, where it is an NSException whose -name and -reason are
// still NSException's (frameworkMethodsOfKind) -- the string itself where it is
// a framework's, "a <class>" where not, "(no reason)" where it has neither --
// and otherwise "a <class> (reason not asked)", named without a send. What an
// @catch (NSException*) holds may be a class of the guest's below NSException
// that answers -reason with its own code, and a log line or an error string is
// no question of the guest's.
inline NSString* exceptionForTheLog(id e) {
    if (!frameworkMethodsOfKind(e, [NSException class], {@selector(name), @selector(reason)})) {
        return [NSString stringWithFormat:@"a %s (reason not asked)", object_getClassName(e)];
    }
    NSException* x = (NSException*)e;
    id said = [x reason] ?: [x name];
    return said ? forTheLog(said, [NSString class]) : @"(no reason)";
}

// The same, with the name in front: "<name>: <reason>", each written as
// exceptionForTheLog writes its string ("(no name)", "(no reason)" for nil), or
// "a <class> (reason not asked)".
inline NSString* exceptionNameAndReasonForTheLog(id e) {
    if (!frameworkMethodsOfKind(e, [NSException class], {@selector(name), @selector(reason)})) {
        return [NSString stringWithFormat:@"a %s (reason not asked)", object_getClassName(e)];
    }
    NSException* x = (NSException*)e;
    return [NSString stringWithFormat:@"%@: %@",
                                      forTheLog([x name], [NSString class]) ?: @"(no name)",
                                      forTheLog([x reason], [NSString class]) ?: @"(no reason)"];
}

// A caught exception's name or reason (`getter`, @selector(name) or
// @selector(reason)): the string where the exception is an NSException whose
// -name and -reason are still NSException's (frameworkMethodsOfKind) and the
// string is a framework's whose methods for `asked` are the framework's
// (frameworkObjectToAsk); nil otherwise, and for an exception raised with none.
// So nil both for an exception that is not a framework's and for a framework's
// raise whose string would be asked through a method a guest's category took
// over -- which is why a test asks as little as it can: see
// frameworkExceptionSays.
inline NSString* frameworkExceptionString(id e, SEL getter, std::initializer_list<SEL> asked) {
    if (getter != @selector(name) && getter != @selector(reason)) return nil;
    if (!frameworkMethodsOfKind(e, [NSException class], {@selector(name), @selector(reason)})) {
        return nil;
    }
    id s = getter == @selector(name) ? [(NSException*)e name] : [(NSException*)e reason];
    return frameworkObjectToAsk(s, [NSString class], asked) ? (NSString*)s : nil;
}

// For a test that decides by a raise's text what to do with it: whether the
// caught exception's name or reason holds `text`, found by
// -rangeOfString:options: with `options` -- 0 for anywhere, NSAnchoredSearch
// for a prefix, NSCaseInsensitiveSearch with either.
//
// Such a test is written for one raise of a framework's: NSException's own
// class with a framework's string. An exception the rule will not let be asked
// is not that raise, and false is what the test answers any raise it does not
// recognise -- so it is raised on, or not sent again, as before.
//
// One selector and that one: the string is asked only -rangeOfString:options:,
// whatever the test is -- contains, prefix or case-blind -- because the
// method a test asks has to be the framework's for the raise to be recognised
// at all, and the bridge installs a guest's category on the framework class it
// names. An app written before iOS 8 often brings its own -containsString:
// or -hasPrefix: on NSString; asked through either, UIKit's own raise read as
// unknown (and before the rule, the guest's method answered -- once with a NO,
// for want of the turn). -rangeOfString:options: is the one every one of them
// is built on, and no app has a reason to bring its own.
inline bool frameworkExceptionSays(id e, SEL getter, NSString* text,
                                   NSStringCompareOptions options) {
    NSString* s = frameworkExceptionString(e, getter, {@selector(rangeOfString:options:)});
    // Tested for nil first: -rangeOfString:options: sent to nil answers
    // location 0, which is not NSNotFound.
    return s && [s rangeOfString:text options:options].location != NSNotFound;
}

// Whether a caught exception's name or reason is `exact`: the same object
// first -- a framework names its raises with its own constants, and comparing
// two pointers asks nothing -- and otherwise the same characters, by -length
// and an anchored -rangeOfString:options:, which is as little as equality can
// ask. See frameworkExceptionSays.
inline bool frameworkExceptionIs(id e, SEL getter, NSString* exact) {
    NSString* s = frameworkExceptionString(e, getter, {});
    if (!s || !exact) return false;
    if (s == exact) return true;
    if (!frameworkObjectToAsk(s, [NSString class],
                              {@selector(length), @selector(rangeOfString:options:)})) {
        return false;
    }
    const NSRange at = [s rangeOfString:exact options:NSAnchoredSearch];
    return at.location == 0 && at.length == exact.length && s.length == exact.length;
}

// A string's UTF-8 for a C-string line or an error string, never null: what
// frameworkUTF8 answers, or "(not UTF-8)" where it answers nothing. -UTF8String
// answers null for a string it cannot convert -- a reason holding a lone
// surrogate, which a guest's own string handed to a predicate or to KVC can
// be -- and appending null to a std::string is a strlen of address zero. Meant
// for what forTheLog and exceptionForTheLog hand back, which is a framework's
// string or one made here.
inline const char* utf8ForTheLog(id s) {
    const char* u = frameworkUTF8(s);
    return u ? u : "(not UTF-8)";
}

// exceptionForTheLog and exceptionNameAndReasonForTheLog as a std::string,
// for an error string: never empty of meaning, never null, and made inside a
// pool of its own, because the send that raised may be a guest worker's, whose
// pool -- if it has one -- is the guest's and may never be drained.
inline std::string exceptionForTheLogUTF8(id e) {
    @autoreleasepool {
        return utf8ForTheLog(exceptionForTheLog(e));
    }
}
inline std::string exceptionNameAndReasonForTheLogUTF8(id e) {
    @autoreleasepool {
        return utf8ForTheLog(exceptionNameAndReasonForTheLog(e));
    }
}

}  // namespace ios32
#endif
