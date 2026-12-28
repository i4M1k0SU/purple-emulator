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

namespace {

// Whether a type is an object ('@'), a value of an accessor no object can be
// passed for ('{'), or neither.
char kindOfValue(const char* type) {
    while (*type && strchr("rnNoORV", *type)) ++type;
    return *type == '@' || *type == '#' ? '@' : *type == '{' || *type == 'f' || *type == 'd' ? '{' : '\0';
}

struct KeyedAccessors {
    std::mutex mutex;
    // Of each class, by selector. The classes are the process's, and so are the
    // trampolines, which a later session of the same guest is given.
    std::unordered_map<const void*, std::unordered_map<std::string, IMP>> of;

    IMP find(Class cls, const std::string& selector) {
        std::lock_guard<std::mutex> held(mutex);
        auto c = of.find((__bridge const void*)cls);
        if (c == of.end()) return nullptr;
        auto a = c->second.find(selector);
        return a == c->second.end() ? nullptr : a->second;
    }
};
KeyedAccessors& keyedAccessors() {
    static KeyedAccessors* all = new KeyedAccessors;
    return *all;
}

std::string setterOfKey(NSString* key) {
    std::string name = key.UTF8String ?: "";
    if (!name.empty()) name[0] = static_cast<char>(toupper(name[0]));
    return "set" + name + ":";
}

}  // namespace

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

void noteKeyedAccessor(Class cls, const std::string& name, void* code) {
    KeyedAccessors& all = keyedAccessors();
    std::lock_guard<std::mutex> held(all.mutex);
    all.of[(__bridge const void*)cls][name] = (IMP)code;
}

// Key-value coding's two calls on a class with such accessors, once its methods
// are on it: one it has of its own is left to it.
void leadKeysToTheirAccessors(Class cls) {
    const SEL set = @selector(setValue:forKey:), get = @selector(valueForKey:);
    class_addMethod(cls, set, imp_implementationWithBlock(^(id self, id value, NSString* key) {
        const std::string name = setterOfKey(key);
        if (IMP own = keyedAccessors().find(cls, name)) {
            ((void (*)(id, SEL, id))own)(self, sel_registerName(name.c_str()), value);
            return;
        }
        objc_super above{self, class_getSuperclass(cls)};
        ((void (*)(objc_super*, SEL, id, id))objc_msgSendSuper)(&above, set, value, key);
    }), "v@:@@");
    class_addMethod(cls, get, imp_implementationWithBlock(^id(id self, NSString* key) {
        const std::string name = key.UTF8String ?: "";
        if (IMP own = keyedAccessors().find(cls, name))
            return ((id (*)(id, SEL))own)(self, sel_registerName(name.c_str()));
        objc_super above{self, class_getSuperclass(cls)};
        return ((id (*)(objc_super*, SEL, id))objc_msgSendSuper)(&above, get, key);
    }), "@@:@");
}
