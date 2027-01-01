// Part of core/src/bridge/objc_bridge.mm, included there inside namespace ios32.
// It is not compiled by itself.

// ---- an accessor of the guest's that shares only its name with a framework's
//
// A guest's method that overrides a framework's is registered under the
// framework's encoding, because that is how the framework calls it. A guest's
// view can have an outlet named `center`, or `transform`, or any other name UIView
// has a property by: `@property (assign) UIImageView* center`. That is an override
// by its name and no such thing by what it is for, and nothing but the guest and
// key-value coding knew it on a device, where the systems of the time did not ask
// a view of the guest's for its -center. Here both sides were broken.
// A nib's connection is -setValue:forKey:, which read the class's encoding, took
// the outlet for a point and asked the image view for its -pointValue, so that
// neither the nib nor the -viewDidLoad that loaded it came to its end; and
// today's UIKit asks a view for its centre and was answered with the outlet.
//
// So where one is an object and the other a struct or a floating number, the class
// keeps the framework's method for the framework, the guest's own sends go to the
// guest's as they do (guest_imps_), and key-value coding is led to the guest's
// by an override of its two calls on the guest's class. Only between those kinds: a
// word declared as another word is the same register, and an override written
// that way is meant.
//
// The same is done for an accessor of any kind whose name its framework took after
// the guest was built: -menu, -role, -anchorPoint. Nobody but the guest and key-value
// coding knew it then, and today's frameworks ask for it on their own account. See
// docs/bridge.md, "A name the framework took since".

namespace {

// Whether a type is an object ('@'), a value of an accessor no object can be
// passed for ('{'), or neither.
char kindOfValue(const char* type) {
    while (*type && strchr("rnNoORV", *type)) ++type;
    return *type == '@' || *type == '#' ? '@' : *type == '{' || *type == 'f' || *type == 'd' ? '{' : '\0';
}

struct KeyedAccessor {
    IMP code = nullptr;
    bool object = false;  // what it gives or takes is one
};

struct KeyedAccessors {
    std::mutex mutex;
    // Of each class, by selector. The classes are the process's, and so are the
    // trampolines, which a later session of the same guest is given.
    std::unordered_map<const void*, std::unordered_map<std::string, KeyedAccessor>> of;

    KeyedAccessor find(Class cls, const std::string& selector) {
        std::lock_guard<std::mutex> held(mutex);
        auto c = of.find((__bridge const void*)cls);
        if (c == of.end()) return {};
        auto a = c->second.find(selector);
        return a == c->second.end() ? KeyedAccessor{} : a->second;
    }
};
KeyedAccessors& keyedAccessors() {
    static KeyedAccessors* all = new KeyedAccessors;
    return *all;
}

std::string capital(std::string name) {
    if (!name.empty()) name[0] = static_cast<char>(toupper(name[0]));
    return name;
}

std::string setterOfKey(NSString* key) {
    return "set" + capital(key.UTF8String ?: "") + ":";
}

// The key an accessor of no object is under: key-value coding boxes and unboxes what
// the method says it gives or takes, so the accessor is on the class by this name too,
// which no framework and no guest has.
std::string ownKey(const std::string& accessor) {
    return "ios32own_" + (accessor.back() == ':' ? accessor.substr(3, accessor.size() - 4) : accessor);
}

}  // namespace

// The version of iOS that gave a framework's class, or one above it, an accessor or a
// method of this name after the guest was linked, and 0 where none did. One name of
// iOS 8's is among them, for a view's own -maskView was common and today's UIKit asks
// for it each time a view is put into another and raises where it is that view. Any
// other of iOS 7 to 9 is left an override: an app could be written for the system
// after its SDK's, and an iPhone 5 would have asked it too.
unsigned versionThatTookTheName(Class framework, const std::string& name) {
    const unsigned linked = static_cast<unsigned>(guestLinkedSdkTold());
    for (Class k = framework; k; k = class_getSuperclass(k)) {
        unsigned version = versionThatTook(class_getName(k), name.c_str());
        if (!version && (name == "maskView" || name == "setMaskView:") && !strcmp(class_getName(k), "UIView"))
            version = 8;
        if (version) return version > linked ? version : 0;
    }
    return 0;
}

// Whether a method is a property's: one that only answers, or a setter.
bool isAnAccessor(const std::string& name, const char* encoding) {
    while (*encoding && strchr("rnNoORV", *encoding)) ++encoding;
    const size_t colon = name.find(':');
    if (colon == std::string::npos) return *encoding != 'v';
    return *encoding == 'v' && colon + 1 == name.size() && name.size() > 4 && name.compare(0, 3, "set") == 0 &&
           isupper(static_cast<unsigned char>(name[3]));
}

// Whether a guest's accessor and the framework's of the same name are two
// things, by their encodings.
bool accessorOfAnotherKind(const std::string& name, const char* theirs, const std::string& own) {
    if (!theirs || own.empty()) return false;
    const size_t colon = name.find(':');
    if (colon == std::string::npos) return kindOfValue(own.c_str()) == '@' && kindOfValue(theirs) == '{';
    if (colon + 1 != name.size() || name.compare(0, 3, "set") != 0) return false;
    const char mine[] = {encodedArgType(own.c_str(), 0), 0}, given[] = {encodedArgType(theirs, 0), 0};
    return kindOfValue(mine) == '@' && kindOfValue(given) == '{';
}

void noteKeyedAccessor(Class cls, const std::string& name, const std::string& encoding, void* code) {
    const bool sets = name.back() == ':';
    const char kind[] = {sets ? encodedArgType(encoding.c_str(), 0) : '\0', '\0'};
    const bool object = kindOfValue(sets ? kind : encoding.c_str()) == '@';
    if (!object) {
        const std::string own = sets ? "set" + capital(ownKey(name)) + ":" : ownKey(name);
        class_addMethod(cls, sel_registerName(own.c_str()), (IMP)code, encoding.c_str());
    }
    KeyedAccessors& all = keyedAccessors();
    std::lock_guard<std::mutex> held(all.mutex);
    all.of[(__bridge const void*)cls][name] = {(IMP)code, object};
}

// Key-value coding's two calls on a class with such accessors, once its methods
// are on it: one it has of its own is left to it.
void leadKeysToTheirAccessors(Class cls) {
    const SEL set = @selector(setValue:forKey:), get = @selector(valueForKey:);
    class_addMethod(cls, set, imp_implementationWithBlock(^(id self, id value, NSString* key) {
        const std::string name = setterOfKey(key);
        const KeyedAccessor own = keyedAccessors().find(cls, name);
        if (own.object) {
            ((void (*)(id, SEL, id))own.code)(self, sel_registerName(name.c_str()), value);
            return;
        }
        if (own.code) key = [NSString stringWithUTF8String:ownKey(name).c_str()];
        objc_super above{self, class_getSuperclass(cls)};
        ((void (*)(objc_super*, SEL, id, id))objc_msgSendSuper)(&above, set, value, key);
    }), "v@:@@");
    class_addMethod(cls, get, imp_implementationWithBlock(^id(id self, NSString* key) {
        const std::string asked = key.UTF8String ?: "";
        for (const std::string& name : {asked, "is" + capital(asked)}) {
            const KeyedAccessor own = keyedAccessors().find(cls, name);
            if (own.object) return ((id (*)(id, SEL))own.code)(self, sel_registerName(name.c_str()));
            if (own.code) {
                key = [NSString stringWithUTF8String:ownKey(name).c_str()];
                break;
            }
        }
        objc_super above{self, class_getSuperclass(cls)};
        return ((id (*)(objc_super*, SEL, id))objc_msgSendSuper)(&above, get, key);
    }), "@@:@");
}

#if TARGET_OS_IPHONE
namespace {

const void* imageOf(const void* address) {
    Dl_info in{};
    return dladdr(address, &in) ? in.dli_fbase : nullptr;
}

// The code that made the call this side is in: the first return address above this
// one that lies in another image. libffi, which a call comes in by, is in this one.
const void* callerFromOutside() {
    struct Frame {
        const Frame* up;
        const void* back;
    };
    static const void* const ours = imageOf(reinterpret_cast<const void*>(&callerFromOutside));
    const Frame* frame = static_cast<const Frame*>(__builtin_frame_address(0));
    for (int i = 0; frame && i < 32; ++i, frame = frame->up) {
        const void* const back = ptrauth_strip(frame->back, ptrauth_key_return_address);
        if (!back || imageOf(back) != ours) return back;
    }
    return nullptr;
}

}  // namespace

// Whether UIKit calls a guest's method on its own account, which for a name it took
// after the guest was built is a call of UIKit's own method. A control's action or a
// gesture's is the guest's wish, and so is whatever comes of another framework: a
// timer, a delayed perform, a notification, a key.
bool calledByUIKitItself(id first) {
    Dl_info in{};
    const void* const caller = callerFromOutside();
    if (!caller || !dladdr(caller, &in) || in.dli_fbase != imageOf((__bridge const void*)UIResponder.class)) return false;
    static const void* const sends = ptrauth_strip(
        reinterpret_cast<const void*>(
            class_getMethodImplementation(UIApplication.class, @selector(sendAction:to:from:forEvent:))),
        ptrauth_key_function_pointer);
    return in.dli_saddr != sends && ![first isKindOfClass:UIGestureRecognizer.class];
}
#endif
