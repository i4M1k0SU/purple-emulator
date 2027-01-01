// Part of core/src/bridge/objc_bridge.mm: guest Objective-C metadata: finding a class by address or name, displaced methods; then appearance proxies, the launcher's settings and shutdown().
// ---- guest Objective-C metadata, ILP32 layout ---------------------------
namespace {
constexpr uint32_t kClassSuperclass = 4;
constexpr uint32_t kClassData = 16;
constexpr uint32_t kRoInstanceStart = 4;
constexpr uint32_t kRoInstanceSize = 8;
constexpr uint32_t kRoName = 16;
constexpr uint32_t kRoMethods = 20;
constexpr uint32_t kRoIvars = 28;
constexpr uint32_t kIvarSize = 20;
// category_t. Its two method lists have exactly the shape a class's do, which
// is what lets the category path be a lookup in front of the class path's
// machinery rather than a second copy of it.
constexpr uint32_t kCategoryName = 0;
constexpr uint32_t kCategoryClass = 4;
constexpr uint32_t kCategoryMethods = 8;
constexpr uint32_t kCategoryClassMethods = 12;
constexpr uint32_t kCategoryInstanceProperties = 20;
constexpr uint32_t kCategorySize = 24;
}  // namespace

void* ObjCBridge::classForGuestAddress(uint32_t addr) const {
    auto it = guest_classes_.find(addr);
    return it == guest_classes_.end() ? nullptr : it->second;
}

// An instance of a guest class begins with libobjc's isa and not with the
// address of the guest's class_t: eight bytes, the class's address with flags in
// its three low bits, the first of which says there are flags. What the guest
// reads of it is the low half. An app of the time read it often enough -- `isa`
// was a public ivar, and object_getClass() came with Mac OS X 10.5 -- and handed
// it to the runtime's functions as a class:
//
//     Method m = class_getInstanceMethod(target->isa, sel_registerName(name));
//
// A game's scripts called their methods so. No class was found, so none had an
// -init, the script asked for -init: instead, and no song of the game began.
// Where the word was mapped in the guest's window, libobjc was given that place
// for a class and the launcher died of it.
//
// So such a word is the class it names, wherever a class or an object is looked
// up. No class_t of a guest's and no object is at an odd address. One that
// libobjc put under the guest's class later, as key-value observing does, is
// found among the classes the runtime made while the program ran.
//
// What the guest compares itself stays as it is: `x->isa == [Foo class]` is no.
void* ObjCBridge::classAnIsaWordNames(uint32_t word) const {
    if (!(word & 1u)) return nullptr;
    const uint32_t low = word & ~7u;
    std::unique_lock<std::mutex> lock(isa_words_mutex_);
    auto it = classes_by_low_half_.find(low);
    if (it == classes_by_low_half_.end() && isa_words_of_ != guest_classes_.size()) {
        classes_by_low_half_.clear();
        for (const auto& [addr, cls] : guest_classes_) {
            if (!cls || class_isMetaClass((Class)cls)) continue;
            const uint64_t at = reinterpret_cast<uintptr_t>(cls);
            auto [slot, fresh] = classes_by_low_half_.emplace(static_cast<uint32_t>(at), cls);
            if (!fresh && slot->second != cls) slot->second = nullptr;
        }
        isa_words_of_ = guest_classes_.size();
        it = classes_by_low_half_.find(low);
    }
    if (it != classes_by_low_half_.end()) return it->second;
    lock.unlock();
    // No address, and nothing to walk the runtime's classes for.
    if (low < 0x10000) return nullptr;
    __block std::vector<Class> alike;
    objc_enumerateClasses(OBJC_DYNAMIC_CLASSES, nullptr, nullptr, nullptr, ^(Class cls, BOOL*) {
        if (static_cast<uint32_t>(reinterpret_cast<uintptr_t>(cls)) == low) alike.push_back(cls);
    });
    for (Class cls : alike) {
        if (class_isMetaClass(cls) || !isRegisteredClass((const void*)cls)) continue;
        for (Class c = cls; c; c = class_getSuperclass(c))
            if (isSynthesisedClass((const void*)c)) return (void*)cls;
    }
    return nullptr;
}

void* ObjCBridge::classForGuestName(const std::string& name) const {
    auto it = classes_by_guest_name_.find(name);
    return it == classes_by_guest_name_.end() ? nullptr : it->second;
}

// ---- bytes that are an object only to the guest --------------------------
//
// An instance of a guest class is made by this side: +alloc puts a host isa
// in its first eight bytes and every ivar offset the guest reads has been
// moved to make room. But libobjc asks nothing of an object except that its
// first word is a class, and a guest may write the address of one of its own
// classes into bytes it laid out itself and send those a message. The device
// reads the isa, finds the method in the guest's class and runs it with the
// bytes as self.
//
// The blocks runtimes apps linked into themselves before the system had one
// are built on exactly that. Their block literals carry, where the system's
// carry __NSConcreteStackBlock, a class the app defines -- with -copy,
// -retain and -release of its own that call the runtime's C functions on
// self as a struct -- and the heap copy the runtime makes carries another.
// One of them goes a step further and keeps cells of its own under the
// system's names, into which it copies the first 128 bytes of its classes
// when it loads: the literal's isa is then a copy of a class record, which
// libobjc reads as well as the record it was copied from.
//
// Only a class with no ivars. A class with ivars has had them moved, so its
// methods run on four-byte-isa bytes would read every one of them from the
// wrong place; such bytes are an instance only once they are made into one
// (see the hand-made instance in msgSendBody). A class with none reaches
// nothing through an ivar offset, and its methods can only be reading the
// bytes as what the guest laid out.
bool ObjCBridge::guestBytesSendWanted() {
    // IOS32_GUEST_BYTES_SEND=0 refuses these sends as they were refused
    // before, so that an app can be run both ways and compared.
    static const bool on = [] {
        const char* v = getenv("IOS32_GUEST_BYTES_SEND");
        return !(v && strcmp(v, "0") == 0);
    }();
    return on;
}

const void* ObjCBridge::guestBytesClass(uint32_t addr) const {
    if (!guestBytesSendWanted()) return nullptr;
    if (addr < 0x1000 || (addr & 3) || isHandle(addr) || Loader::isTrap(addr)) return nullptr;
    if (!memory_.isMapped(addr) || memory_.regionEnd(addr) < static_cast<uint64_t>(addr) + 8)
        return nullptr;
    const uint32_t isa = memory_.read<uint32_t>(addr);
    if (!isa || (isa & 3) || isHandle(isa) || !memory_.isMapped(isa) ||
        memory_.regionEnd(isa) < static_cast<uint64_t>(isa) + kClassData + 4)
        return nullptr;
    // The system's own block cells are answered by the block arms.
    if (isGuestBlockLiteral(addr)) return nullptr;
    Class cls = nil;
    auto known = guest_classes_.find(isa);
    if (known != guest_classes_.end()) {
        cls = (Class)known->second;
    } else {
        // A copy of a class record: its first word is the metaclass the
        // record names and its data word the record's own. The class is the
        // one that metaclass belongs to.
        auto meta = guest_classes_.find(memory_.read<uint32_t>(isa));
        if (meta == guest_classes_.end() || !class_isMetaClass((Class)meta->second))
            return nullptr;
        Class of = objc_getClass(class_getName((Class)meta->second));
        auto record = of ? synthesised_guest_.find((const void*)of) : synthesised_guest_.end();
        if (record == synthesised_guest_.end() || !record->second ||
            object_getClass(of) != (Class)meta->second || !memory_.isMapped(record->second) ||
            memory_.regionEnd(record->second) <
                static_cast<uint64_t>(record->second) + kClassData + 4 ||
            memory_.read<uint32_t>(record->second) != memory_.read<uint32_t>(isa) ||
            memory_.read<uint32_t>(record->second + kClassData) !=
                memory_.read<uint32_t>(isa + kClassData))
            return nullptr;
        cls = of;
    }
    if (!cls || class_isMetaClass(cls) || !isSynthesisedClass((const void*)cls) ||
        swiftMetadataFor((const void*)cls))
        return nullptr;
    // No ivars, by the guest's own count: an isa and nothing after it.
    const uint32_t ro = memory_.read<uint32_t>(isa + kClassData) & ~3u;
    if (!ro || !memory_.isMapped(ro) ||
        memory_.regionEnd(ro) < static_cast<uint64_t>(ro) + kRoInstanceSize + 4 ||
        memory_.read<uint32_t>(ro + kRoInstanceSize) > 4)
        return nullptr;
    return (const void*)cls;
}

uint32_t ObjCBridge::guestBytesImp(const void* cls_v, const void* sel, uint32_t* block) {
    if (block) *block = 0;
    Class cls = (Class)cls_v;
    // The walk msgSendBody makes for an instance, with the same three stops:
    // a method an exchange gave a framework's body, the forwarder, and a
    // framework class nearer the receiver that defines the method itself.
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        const std::pair<const void*, const void*> key{(const void*)c, sel};
        if (guest_imps_withdrawn_.count(key)) return 0;
        auto it = guest_imps_.find(key);
        if (it == guest_imps_.end()) continue;
        if (!it->second || isForwardTrap(it->second)) return 0;
        if (c != cls && nearerClassDefines((const void*)cls, (const void*)c, sel)) return 0;
        if (block) {
            auto blk = guest_imp_blocks_.find(key);
            if (blk != guest_imp_blocks_.end()) *block = blk->second;
        }
        return it->second;
    }
    return 0;
}

bool ObjCBridge::sendToGuestBytes(uint32_t addr, const char* name, uint32_t arg,
                                  uint32_t* out) {
    const void* cls = guestBytesClass(addr);
    if (!cls) return false;
    uint32_t block = 0;
    const uint32_t imp = guestBytesImp(cls, (const void*)sel_registerName(name), &block);
    if (!imp) return false;
    // A block implementation is entered as libobjc enters one: the literal
    // in the place of self, self after it, and no _cmd.
    const std::vector<uint32_t> core =
        block ? std::vector<uint32_t>{block, addr, arg}
              : std::vector<uint32_t>{addr, guestSelector(name), arg};
    uint64_t answer = 0;
    std::string why;
    if (!callGuestPointer(imp, core, {}, &answer, &why)) {
        NSLog(@"ios32: -[%s %s] on the guest's own bytes at %#x FAILED: %s",
              class_getName((Class)cls), name, addr, why.c_str());
        return false;
    }
    ++messages_;
    ++guest_bytes_sends_;
    if (out) *out = static_cast<uint32_t>(answer);
    return true;
}

// The class a guest `@catch (Foo *)` names.
//
// The type table of an Objective-C exception table does not hold classes. It
// holds `_OBJC_EHTYPE_$_Foo`, the record libobjc gives every class a catch can
// name: a vtable it would dispatch __do_catch through, the mangled name, and
// -- the only word this side wants -- the class. A guest that catches a class
// of its own has a record its own image defines and the linker filled in, so
// the class in it is a guest class_t.
//
// Asked for by address rather than through objectFor, because objectFor
// answers *something* for any mapped guest address: a record read as a class
// is a pointer the host would then be asked isKindOfClass: about. See
// [[ios32-validate-without-messaging]] -- every host crash so far came from
// asking a pointer what it is.
void* ObjCBridge::catchClassFor(uint32_t at) const {
    auto known = [&](uint32_t a) -> void* {
        if (!a) return nullptr;
        // A class the guest declared, which this side synthesised a native one
        // for at load.
        if (void* c = classForGuestAddress(a)) return c;
        // ...or one of this side's own, however the guest was given it: a
        // handle, or the guest-readable class_t a Swift guest gets instead.
        if (isHandle(a) || shadow_addrs_.count(a)) {
            void* o = objectFor(a);
            return o && object_isClass((id)o) ? o : nullptr;
        }
        return nullptr;
    };
    if (void* c = known(at)) return c;
    // Not a class, so a record -- and the class is its third word. One step
    // only: a record whose class word is another record is not a shape
    // anything emits, and following it would be a loop over guest memory.
    if (!at || memory_.regionEnd(at) < static_cast<uint64_t>(at) + kObjcEhTypeSize)
        return nullptr;
    return known(memory_.read<uint32_t>(at + kObjcEhTypeClass));
}

// A Swift class name as the Swift runtime registers it, out of the mangled
// name the compiler put in the binary.
//
// `_TtC6Module4Name` is `_Tt`, one `C` per level of nesting, then a
// length-prefixed module and a length-prefixed name per level. What the runtime
// registers with libobjc is not that: a class declared in Swift answers
// `class_getName` with `Module.Name`, dots and all -- measured, by compiling
// one and asking, because Foundation does no demangling of its own and it is
// the runtime that renames the class as it realises it. This side loads the
// guest's `class_ro_t` and registers what is written there, so without this the
// guest sees a name no device would give it.
//
// Realm decides whether a class is a Swift one by looking for a dot, and
// treats a leftover `_TtC` prefix as a class nested inside another
// declaration -- which is a thing it refuses to store. A guest that asks Realm
// for its schema is answered with "RLMObject subclasses cannot be nested within
// other declarations".
//
// Anything this cannot account for in full is left exactly as it was: a
// mangling with punycode or a private discriminator in it is a name this
// does not know how to write out, and half-demangling one would be worse
// than not touching it.
static std::string demangledSwiftClassName(const std::string& n) {
    if (n.compare(0, 3, "_Tt") != 0) return n;
    size_t i = 3, depth = 0;
    while (i < n.size() && n[i] == 'C') { ++i; ++depth; }
    if (!depth) return n;  // a struct, an enum, a protocol: not ours to write
    std::vector<std::string> parts;
    for (size_t k = 0; k <= depth; ++k) {
        size_t d = i;
        while (d < n.size() && isdigit(static_cast<unsigned char>(n[d]))) ++d;
        if (d == i) return n;  // `Ss`, `X...`, a substitution: not a length
        const size_t len = strtoul(n.substr(i, d - i).c_str(), nullptr, 10);
        if (!len || d + len > n.size()) return n;
        parts.push_back(n.substr(d, len));
        i = d + len;
    }
    if (i != n.size()) return n;  // something follows that this did not read
    std::string out = parts[0];
    for (size_t k = 1; k < parts.size(); ++k) out += "." + parts[k];
    return out;
}

// The name the guest compiled against, out of the name this side registered.
//
// A class here is registered under a prefix that keeps two apps' classes apart
// in the one host runtime. The guest never asked for that and must never see
// it: it compares class names against its own literals, puts them in archives,
// and -- the one that found this -- parses them.
//
// Realm walks the runtime for RLMObject subclasses and demangles the Swift
// names with a scanner, then checks that what it scanned reaches the end of
// the string. A prefixed name scans as its module and its class and then ends
// short of the end, so Realm concludes the class is nested inside another
// declaration and raises. NSStringFromClass had always taken the prefix off;
// class_getName had not, and Realm's schema builder is C and asks the second
// one.
//
// Taken off in full rather than by a fixed six characters: that left
// `2_EAGLView` for every class that had lost the race for a name.
//
// And a class of today's Foundation that iOS 9 did not have, or a stand-in of
// this side's for one of Foundation's, is said by the name iOS 9 gave the
// object: a short string is an __NSCFString, an array of one an __NSArrayI,
// the preferences an NSUserDefaults (ios32::eraClassName). A guest compares
// these with its own literals -- "__NSCFString", "__NSArrayI" -- to tell a
// string from a number in a JSON library of the era, and NSTaggedPointerString
// was no name a 32-bit app could have written. IOS32_ERA_CLASS_NAMES=0 says
// today's names.
//
// And the launcher's own application, which a guest that made none of its own
// is handed by +sharedApplication, is said by UIApplication's name: its class
// is SwiftUI's subclass, and an iPhone of iOS 9 said "UIApplication" for
// [[UIApplication sharedApplication] class] (tools/devprobe,
// fw.device.UIApplication), and a guest that compares the name with its own
// literal, or writes it down, read SwiftUI's mangled one; see
// namesTheHostsApplication. Only the name is told: the class is the host's
// still, so -isKindOfClass: answers as before, and -isMemberOfClass: of
// UIApplication still says no. IOS32_ERA_CLASS_NAMES=0 says SwiftUI's name.
#if TARGET_OS_IPHONE
static bool namesTheHostsApplication(const void* cls, const void* app_class, const void* base) {
    if (!cls || !app_class || !base || cls == base) return false;
    for (Class k = (Class)app_class; k && k != (Class)base; k = class_getSuperclass(k)) {
        if ((const void*)k == cls) return true;
    }
    return false;
}
#endif

std::string ObjCBridge::guestVisibleClassName(void* cls) const {
    std::string n = cls ? class_getName((Class)cls) : "";
    static const bool era_names = [] {
        const char* v = getenv("IOS32_ERA_CLASS_NAMES");
        return !(v && strcmp(v, "0") == 0);
    }();
    if (era_names) {
        if (const char* era = ios32::eraClassName(n.c_str())) return era;
#if TARGET_OS_IPHONE
        if (namesTheHostsApplication(cls, g_hosts_application_class.load(std::memory_order_relaxed),
                                     (const void*)[UIApplication class]))
            return "UIApplication";
#endif
    }
    return classNameTheGuestWrote(classPrefix(), n);
}

// `n` as it is registered, `mine` the prefix of the app that runs.
static std::string classNameTheGuestWrote(const std::string& mine, std::string n) {
    if (!mine.empty() && n.compare(0, mine.size(), mine) == 0) {
        n = n.substr(mine.size());
        // The backstop form, `<prefix>2_Name`, for two apps that slug the
        // same. Only digits followed by an underscore, so a guest class
        // genuinely called `2_Thing` keeps its name.
        size_t d = 0;
        while (d < n.size() && isdigit(static_cast<unsigned char>(n[d]))) ++d;
        if (d && d < n.size() && n[d] == '_') n = n.substr(d + 1);
    } else if (n.compare(0, 6, "ios32_") == 0) {
        // Another app's class, which the guest can still be handed -- a
        // superclass it shares, say. Its own prefix is not ours to parse
        // beyond the part every one of them starts with.
        n = n.substr(6);
    }
    return demangledSwiftClassName(n);
}

// Whether the guest's own protocol lists are copied onto its host stand-ins,
// which is what decides whether -conformsToProtocol: tells the truth.
//
// It was off for everybody once, and the reason looked worth more than the
// feature. With the list in place Fabric stops refusing a guest's own Answers
// kit -- which is correct -- and then runs the rest of that kit's
// initialisation, and a guest's launch ended there: a lazy static came back nil
// and the fast path its compiler inlined in front of dispatch_once dereferenced
// it. That is the shape of a once whose predicate reads done before its block
// has run, which is what this side's dispatch_once did then: a second thread
// arriving while the first was still inside the block went straight past and
// read what the block had not finished making. Latecomers wait for the block
// now (see the _dispatch_once arm), and that guest is answered as every other
// is.
//
// And a guest can need the truth to be playable at all. A Unity game asks the
// engine to load an asset bundle, Unity hands the request to the app's own
// UnityWWWConnectionDelegate, and that delegate opens with
//
//     NSAssert([self conformsToProtocol:@protocol(UnityWWWRequestProvider)], ...)
//
// -- "You MUST implement UnityWWWRequestProvider protocol". Answering no
// raises out of the display link, which leaves Unity's PlayerLoop marked
// entered and the game saying "PlayerLoop called recursively!" once a frame
// for as long as it is left running.
//
// So it is the truth for every guest. IOS32_GUESTPROTOCOLS=0 says no for all
// of them, for a run to be compared with itself.
bool ObjCBridge::guestProtocolsWanted() const {
    if (guest_protocols_ >= 0) return guest_protocols_ != 0;
    if (const char* v = getenv("IOS32_GUESTPROTOCOLS")) {
        guest_protocols_ = *v == '0' ? 0 : 1;
        return guest_protocols_ != 0;
    }
    guest_protocols_ = 1;
    return true;
}

const std::string& ObjCBridge::classPrefix() const {
    return class_prefix_;
}

// The staged directory's own name, which is the bundle id -- the one thing
// that tells two apps apart and does not move between processes. A host that
// runs a single image never sets a bundle path and keeps the bare prefix,
// which is what it always had.
//
// Worked out where the path is set (setGuestBundlePath), and not on the first
// classPrefix(). On a first launch that first asking was materialiseClass
// naming a new class. A second launch of the app in the same process is handed
// the classes the first one made (see ClassRealm) and names none, so the
// prefix stayed empty until something else happened to ask -- and
// guestOwnsController read the member itself. Every class name starts with
// an empty prefix: every controller presented was taken for the guest's, made
// full screen and marked as the guest's presentation (UIKit's image picker
// that a guest had asked for was, in a crawl's second session of one app and
// not in its first), and isLauncherController answered no for the launcher's
// own. Set at the start, a first launch and a second answer the same whoever
// asks first; filled on asking, it was also a write, from a const accessor
// that guest threads reach.
std::string ObjCBridge::classPrefixFor(const std::string& bundle_path) {
    std::string prefix = "ios32_";
    const size_t slash = bundle_path.find_last_of('/');
    const std::string leaf =
        slash == std::string::npos ? bundle_path : bundle_path.substr(slash + 1);
    if (!leaf.empty()) {
        // Anything that is not a C identifier character becomes one, because
        // this ends up as a class name: `com.example.name` is the usual shape
        // and the dots are the only thing in the way.
        for (char c : leaf)
            prefix += (isalnum(static_cast<unsigned char>(c)) ? c : '_');
        prefix += '_';
    }
    return prefix;
}

// Never true of every name: an empty prefix, which matched all of them, is
// read as matching none.
bool ObjCBridge::isThisAppsClassName(const char* name) const {
    const std::string& mine = classPrefix();
    return name && !mine.empty() && strncmp(name, mine.c_str(), mine.size()) == 0;
}

// An instance an *earlier* session made, which is a narrower question than
// "not ours".
//
// ownsInstance answers false for two different things: a guest object from a
// session that has ended, and any host object at all. The trampoline guard
// wants only the first. Reading it as both declined every category method the
// guest attached to a host class: an override of -[NSString floatValue] was
// refused each time it was reached, and every number the guest parsed came back
// zero.
// A framework method a category has just taken over, remembered so that
// shutdown can put it back. Only the first answer for a given method is kept:
// the second one is this session's own closure, and putting *that* back at the
// end would leave the process pointing at the same dead code the record exists
// to undo.
//
// A class this app synthesised is not the host's and is not recorded: its
// methods go when the session that reads them does, and there is nothing
// underneath to restore.
// The class whose own method list holds a Method, walking up from the class
// it was asked of. A Method is one entry in one class's list, and what the
// runtime answers about it -- its implementation, what setting one changes --
// is that entry's, whatever has been added to a subclass since. nil for a
// Method no class_get*Method here handed out.
// Whether a guest address is inside an image's __objc_data: the class_t and
// metaclass structures themselves, as opposed to the references to them.
bool ObjCBridge::inGuestClassData(uint32_t addr) const {
    return inGuestSection(addr, "__objc_data");
}

bool ObjCBridge::inGuestSection(uint32_t addr, const char* name) const {
    for (const auto& [img, slide] : loader_.images()) {
        const ImageSection* sec = img->sections();
        for (uint32_t i = 0; i < img->sectionCount(); ++i) {
            if (img->str(sec[i].sect_name_off) != name) continue;
            const uint64_t lo = uint64_t(sec[i].addr) + slide;
            if (addr >= lo && addr < lo + sec[i].size) return true;
        }
    }
    return false;
}

void* ObjCBridge::methodHolder(const void* m) const {
    auto owner = method_owner_.find(m);
    if (owner == method_owner_.end()) return nullptr;
    for (Class c = (Class)owner->second; c; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Method* list = class_copyMethodList(c, &n);
        bool here = false;
        for (unsigned i = 0; i < n && !here; ++i) here = list[i] == (Method)m;
        free(list);
        if (here) return (void*)c;
    }
    return nullptr;
}

// A Method is its class's, and the guest's are asked for by a class: class_getInstanceMethod finds
// one higher up where the class has none of its own. A class of UIKit's that had one in the guest's
// day can have none now. On an iPhone 5 a navigation bar, a toolbar and a tab bar each have a
// -drawRect: and a -layoutSubviews (fw.own.*); today they take UIView's. What the guest put in place
// of a bar's then went into UIView: every view drew through the guest's drawing method, the
// launcher's own windows among them, and a layout method that called the original from the bar's
// class found itself until the stack ran out.
//
// So before the guest changes such a method (`give`) the class it named is given one of its own, with
// the body it takes from above, and that one is changed. The classes around it keep theirs, as on the
// guest's phone. The Method the guest has in hand stands for the class's own from then on.
const void* ObjCBridge::methodOfTheClassAsked(const void* m, bool give) {
    const auto owner = method_owner_.find(m);
    const Class asked = owner == method_owner_.end() ? nullptr : (Class)owner->second;
    const Class holder = asked ? (Class)methodHolder(m) : nullptr;
    if (!holder || asked == holder || isSynthesisedClass((const void*)asked)) return m;
    const SEL sel = method_getName((Method)m);
    const std::pair<const void*, const void*> key{(const void*)asked, (const void*)sel};
    if (const auto given = methods_given_.find(key); given != methods_given_.end()) return given->second;
    // One the guest has added there itself is not what it asked for.
    if (!give || !class_addMethod(asked, sel, method_getImplementation((Method)m), method_getTypeEncoding((Method)m)))
        return m;
    const void* const own = (const void*)class_getInstanceMethod(asked, sel);
    method_owner_[own] = (void*)asked;
    methods_given_[key] = own;
    static int said = 0;
    if (said++ < 8) {
        NSLog(@"ios32: %c[%s %s] is inherited from %s now; it is changed on %s alone, as it was when "
              @"the class had its own",
              class_isMetaClass(asked) ? '+' : '-', class_getName(asked), sel_getName(sel),
              class_getName(holder), class_getName(asked));
    }
    return own;
}

// What a class answers a selector with before a category adds a method of
// that name to it: the class's own or an ancestor's, and null when nothing up
// the chain has one. An ancestor's that is this session's own trampoline -- a
// category on the superclass too -- is read as what that one displaced, since
// the trampoline is about to have nothing behind it.
void* ObjCBridge::inheritedForCategory(const void* target, const void* sel) const {
    if (!target || !sel) return nullptr;
    Method m = class_getInstanceMethod((Class)target, (SEL)sel);
    IMP imp = m ? method_getImplementation(m) : nullptr;
    if (!imp) return nullptr;
    for (const auto& d : category_displaced_) {
        if (d.sel != sel) continue;
        Method up = class_getInstanceMethod((Class)d.cls, (SEL)sel);
        if (up && method_getImplementation(up) == imp) return d.was;
    }
    return (void*)imp;
}

void ObjCBridge::noteDisplaced(const void* cls, const void* sel, void* was) {
    if (!cls || !sel || !was) return;
    const char* name = class_getName((Class)cls);
    if (name && strncmp(name, classPrefix().c_str(), classPrefix().size()) == 0)
        return;
    noteBefore(cls, sel, was);
    for (const auto& d : category_displaced_)
        if (d.cls == cls && d.sel == sel) return;
    category_displaced_.push_back({cls, sel, was});
}

// The first touch only, whichever kind it was. See session_before_.
void ObjCBridge::noteBefore(const void* cls, const void* sel, void* was) {
    if (!cls || !sel || !was) return;
    const char* name = class_getName((Class)cls);
    if (name && strncmp(name, classPrefix().c_str(), classPrefix().size()) == 0)
        return;
    for (const auto& d : session_before_)
        if (d.cls == cls && d.sel == sel) return;
    session_before_.push_back({cls, sel, was});
}

const void* ObjCBridge::overriddenBelow(const void* cls, const void* sel) {
    if (!cls || !sel) return nullptr;
    // Built again rather than kept up at every writer of guest_imps_: an
    // entry the index holds that guest_imps_ no longer does only answers the
    // trap that sends from the class asked, which is right for every
    // receiver anyway.
    if (overrides_indexed_ != guest_imps_.size()) {
        overrides_by_sel_.clear();
        for (const auto& [key, imp] : guest_imps_)
            if (imp) overrides_by_sel_[key.second].push_back(key.first);
        overrides_indexed_ = guest_imps_.size();
    }
    auto it = overrides_by_sel_.find(sel);
    if (it == overrides_by_sel_.end()) return nullptr;
    for (const void* c : it->second) {
        if (c == cls) continue;
        for (Class up = class_getSuperclass((Class)c); up; up = class_getSuperclass(up))
            if ((const void*)up == cls) return c;
    }
    return nullptr;
}

void* ObjCBridge::displacedImplementation(const void* receiver, const char* selector) const {
    if (!receiver || !selector) return nullptr;
    if (category_displaced_.empty() && host_exchanges_.empty()) return nullptr;
    SEL sel = sel_getUid(selector);
    for (Class c = object_getClass((id)receiver); c; c = class_getSuperclass(c)) {
        for (const auto& d : category_displaced_)
            if (d.cls == (const void*)c && d.sel == (const void*)sel) return d.was;
    }
    // And an exchange's, which is the same thing done the other way; see
    // exchangedOriginal.
    return exchangedOriginal(receiver, (const void*)sel);
}

void* ObjCBridge::displacedFoundationMethod(const void* receiver,
                                            const char* selector) const {
    if (!receiver || !selector || category_displaced_.empty()) return nullptr;
    static const std::unordered_set<std::string_view> kFoundation = {
        "NSArray", "NSMutableArray", "NSDictionary", "NSMutableDictionary",
        "NSSet", "NSMutableSet", "NSOrderedSet", "NSMutableOrderedSet",
        "NSString", "NSMutableString", "NSAttributedString", "NSMutableAttributedString",
        "NSData", "NSMutableData", "NSNumber", "NSDecimalNumber", "NSValue",
        "NSDate", "NSURL", "NSIndexSet", "NSMutableIndexSet", "NSIndexPath",
        "NSCharacterSet", "NSTimer",
    };
    // Nor what NSObject's protocol asks of every object. A category that
    // writes its own -description for NSDictionary is the guest saying how
    // its objects print, not supplying something its OS lacked, and the
    // framework asking is most often the guest's own %@ going through
    // Foundation.
    static const std::unordered_set<std::string_view> kTheirOwn = {
        "description", "debugDescription", "descriptionWithLocale:",
        "descriptionWithLocale:indent:", "hash", "isEqual:",
    };
    if (kTheirOwn.count(selector)) return nullptr;
    // And a framework's private method, on any class: one whose name starts
    // with an underscore is the framework's own business, and a category of
    // 2012 that happens to define one is not a hook into a method it never
    // knew. UI7Kit defines -[UIBarButtonItem __tintColor] for its own swizzle;
    // iOS 27's UIKit has a -__tintColor of its own, asks it internally, and
    // every ask went through UI7Kit's and back until the guest's re-entry limit
    // stopped it.
    const bool private_name = selector[0] == '_';
    SEL sel = sel_getUid(selector);
    for (Class c = object_getClass((id)receiver); c; c = class_getSuperclass(c)) {
        for (const auto& d : category_displaced_) {
            if (d.cls != (const void*)c || d.sel != (const void*)sel) continue;
            return private_name || kFoundation.count(class_getName(c)) ||
                           classMethodTakingABlock((const void*)c, (const void*)sel)
                       ? d.was
                       : nullptr;
        }
    }
    return nullptr;
}

// And a class method of any framework class that takes a block. A guest of
// before iOS 4 that wanted +[UIView animateWithDuration:animations:] wrote it
// in a category, over +beginAnimations:context: and +commitAnimations, and
// that is not the method today's frameworks mean when they send the name:
// the options are the few its author knew, the completion is an
// animation-did-stop callback of the old interface, and the animations run
// as guest code in the middle of a transition of UIKit's or SwiftUI's own --
// the launcher's too, while it is taking the guest's screen down. The guest
// calls its own; a framework is answered by the framework's.
//
// Asked of the method the class has now, which is the guest's and carries the
// types its category declared: a block there is `@?`. Class methods only --
// an instance method that takes a block is as often a delegate's or an
// override a framework is meant to reach. IOS32_BLOCK_POLYFILL=0 hands the
// frameworks the guest's, as before.
bool ObjCBridge::classMethodTakingABlock(const void* meta, const void* sel) {
    static const bool on = [] {
        const char* v = getenv("IOS32_BLOCK_POLYFILL");
        return !(v && v[0] == '0');
    }();
    if (!on || !class_isMetaClass((Class)meta)) return false;
    Method m = class_getInstanceMethod((Class)meta, (SEL)sel);
    const char* types = m ? method_getTypeEncoding(m) : nullptr;
    return types && strstr(types, "@?") != nullptr;
}

void* ObjCBridge::displacedRootMethod(const void* receiver, const char* selector) const {
    if (!receiver || !selector || (g_hook_aliases.empty() && category_displaced_.empty()))
        return nullptr;
    static Class root = objc_getClass("NSObject");
    static Class root_meta = object_getClass(root);
    SEL sel = sel_getUid(selector);
    for (Class c = object_getClass((id)receiver); c; c = class_getSuperclass(c)) {
        if (c != root && c != root_meta) continue;
        auto alias = g_hook_aliases.find({(const void*)c, (const void*)sel});
        if (alias != g_hook_aliases.end()) {
            Method m = class_getInstanceMethod(c, sel_registerName(alias->second.c_str()));
            return m ? (void*)method_getImplementation(m) : nullptr;
        }
        // And a category's, which takes the method over the other way.
        // A guest's can replace +[NSObject methodForSelector:] and answer 0 for
        // a class it does not know. UIKit asks it of UIWindow and UIView when
        // it registers a view class for idiom initialisation; with 0 the walk
        // went up past UIView and raised on UIResponder in -[UIWindow
        // initWithFrame:], before the guest had a window.
        for (const auto& d : category_displaced_)
            if (d.cls == (const void*)c && d.sel == (const void*)sel) return d.was;
        return nullptr;
    }
    return nullptr;
}

bool ObjCBridge::managedObjectOfAGuestClass(const void* cls) const {
    static Class const managed = objc_getClass("NSManagedObject");
    if (!cls || !managed || object_isClass((id)cls) == NO) return false;
    bool guest = false;
    for (Class k = (Class)cls; k; k = class_getSuperclass(k)) {
        if (k == managed) return guest;
        if (isSynthesisedClass((const void*)k)) guest = true;
    }
    return false;
}

// The room a thread object the framework made is given in the guest's
// memory: none, unless the guest has a thread class of its own with ivars.
// See the arm of handleFor that asks.
//
// The size is the host's for the largest such class, because that is where
// the guest's own code looks: a class below a framework class is laid out by
// this side's runtime, and the guest reads each ivar's offset out of the
// global that runtime's answer was written into.
//
// IOS32_THREAD_SHELL=0 answers 0 for everything, which leaves such an object
// the handle it had: the arm `m32run --threadshell` has to see lose the word.
uint32_t ObjCBridge::plainThreadShellBytes(const void* cls) const {
    static const bool on = [] {
        const char* v = getenv("IOS32_THREAD_SHELL");
        return !(v && v[0] == '0');
    }();
    static Class const thread = [NSThread class];
    if (!on || !cls || !thread) return 0;
    // The guest's side of the question first, because it is asked of every
    // object that is about to be given a handle and for nearly every guest
    // the answer is no thread class at all. Read again only when the guest
    // has more classes than it had.
    if (guest_thread_classes_seen_ != synthesised_classes_.size()) {
        guest_thread_classes_seen_ = synthesised_classes_.size();
        // A thread class that declares nothing has nothing to read off
        // anybody, so only one with ivars of its own counts. Not by its size
        // against NSThread's: a first word can fit in the padding NSThread
        // ends with, and the class is then no larger than its superclass.
        size_t most = 0;
        for (const void* own : synthesised_classes_) {
            if (!classDescendsFrom(own, thread)) continue;
            unsigned declared = 0;
            free(class_copyIvarList((Class)own, &declared));
            if (declared) most = std::max(most, class_getInstanceSize((Class)own));
        }
        guest_thread_bytes_ = static_cast<uint32_t>((most + 15) & ~size_t{15});
    }
    if (!guest_thread_bytes_) return 0;
    // NSThread or a class the framework keeps below it, and never one of the
    // guest's: an instance of those is the guest's own object, allocated in
    // its window, and its ivars are where it reads them already.
    for (Class k = (Class)cls; k; k = class_getSuperclass(k)) {
        if (isSynthesisedClass((const void*)k)) return 0;
        if (k == thread) return guest_thread_bytes_;
    }
    return 0;
}

bool ObjCBridge::belongsToTheGuest(const void* obj) const {
    if (!obj) return false;
    id o = (id)obj;
    for (Class k = object_isClass(o) ? (Class)o : object_getClass(o); k;
         k = class_getSuperclass(k)) {
        if (isSynthesisedClass((const void*)k)) return true;
    }
    return false;
}

bool ObjCBridge::isStaleGuestInstance(const void* obj) const {
    if (!obj || object_isClass((id)obj)) return false;
    const uint8_t* p = static_cast<const uint8_t*>(obj);
    // The object heap is handed out in one direction and never given back, so
    // the slice below this session's first allocation is exactly what earlier
    // sessions were given. Outside guest memory entirely is a host object,
    // which is a legitimate receiver for a category method and no session's to
    // own.
    return p >= memory_.base() + kGuestHeapBase && p < memory_.base() + heap_first_;
}

bool ObjCBridge::ownsInstance(const void* obj) const {
    // Where an instance lives is what says which session made it: every one of
    // them comes out of the object heap, which is handed out in one direction
    // and never given back, so the slice a session was given names its own
    // instances and nobody else's. Classes are shared between sessions on
    // purpose and answer for whichever is live.
    if (!obj || object_isClass((id)obj)) return true;
    const uint8_t* p = static_cast<const uint8_t*>(obj);
    if (p >= memory_.base() + kGuestHeapBase && p < memory_.base() + heap_first_)
        return false;
    return p >= memory_.base() && p < memory_.base() + GuestMemory::kAddressSpace;
}

// The guest's UIAppearance customisations, recorded under a source of their
// own so that the session's end can take them back.
//
// An appearance proxy is the process's. On a device each app had its own
// process, so whatever an app set on [UINavigationBar appearance] ended with
// it. Here it stays on the proxy after the session, for every view made after
// it: the launcher's and the next app's.
//
// UIKit records each setter sent to a proxy under +[_UIAppearance
// _currentAppearanceSource], and +_removeInvocationsForSource: takes back
// everything recorded under one source. Measured on the simulator (iOS 27.2):
// a setter made while a source was current applied to a bar in any window,
// one made before and one made after alike, and removing the source took the
// bar back to its default, and an earlier customisation made under no
// source to that one. The source is the process's, not the thread's, and
// UIKit copies it, so it is a string. The launcher sets no appearance of its
// own, so nothing of its own is recorded under the guest's source.
//
// None of what this uses is in the SDK. UIAppearance.h declares the six class
// methods that hand a proxy out and nothing more: nothing takes a setter
// back, keeps one to some windows, applies one again or makes a proxy afresh.
// _UIAppearance's +_currentAppearanceSource, +_setCurrentAppearanceSource:,
// +_removeInvocationsForSource: and window calls, UIView's
// -_invalidateAppearance, and _UIBarItemAppearance's +_rootAppearancesNode
// and _blindViewAppearances are UIKit's own; every one is in iOS 16.4's
// UIKitCore and in iOS 27.3's shared cache, so they answer on every system
// the launcher runs on. The published way to keep a setter to some views is
// containment: the guest's proxies asked for with
// +appearanceWhenContainedInInstancesOfClasses: and a class of the session's
// own outermost. That is not the same. Every guest window would have to be
// of that class before the first of its views came into it -- a window the
// guest made, of UIWindow or of a subclass of its own, given another class
// under it, which -class and -isMemberOfClass: would tell the guest -- and a
// view already in one is applied again only as it comes into a window or
// after -_invalidateAppearance; each of the guest's sends of +appearance, of
// the containment forms and of the trait collection forms would have to be
// answered with another proxy than the one asked for; and what was set on
// those would stay in UIKit's tree for good, since nothing published takes a
// contained proxy's setters back either. None of it could be measured end to
// end, as a guest's sends to a proxy cannot be made on Mac Catalyst; so the
// source stays.
#if TARGET_OS_IPHONE
// The session does not count what it takes back. UIKit keeps the setters in a
// tree of its own (+_rootAppearancesNode, each proxy's recorded invocations
// and the source each was recorded under), which nothing published reads, and
// the count was only ever for the log: the end used to say how many of
// UIKit's entries it took back and how many were left, and the launcher's
// tab bars' line how many UIKit still held. Neither says so now; what was put
// back on the launcher's bars is still said. Nor is +recursiveDescription,
// UIKit's debugging print of the same tree, any answer: it reads every
// argument into an 8-byte slot of its own frame, so a setter that takes a
// struct writes over the frame and UIKit faults. A simulator probe faults
// that way on a CGSize or a UIEdgeInsets argument.

// The guest's appearance, applied in the guest's windows and in none of the
// launcher's.
//
// Taking a source back takes its setters out of UIKit's tree and does nothing
// else: a value UIKit already set on a view from one of them stays on the
// view (measured on Mac Catalyst 26.7: a launcher's tab bar given a guest's
// tint and background image kept both after +_removeInvocationsForSource:
// and a fresh application, while +recursiveDescription said "No appearance
// invocations have been saved"). And UIKit applies what it holds to a view
// whenever the view comes into a window or its appearance is made invalid --
// a change of traits, the window coming back -- so the launcher's own tab
// bar, in the window behind the guest's, was given what an app had set on
// UITabBar's and UITabBarItem's proxies while it ran, and kept it after: the
// launcher's two tabs came back with their pictures pushed up and their
// titles small and cut.
//
// UIKit can keep a source to windows of its own. A source that has windows
// (+_addWindow:forSource:, which +_windowsForSource: reads back) has its
// setters applied to an object only where the window it is applied in is one
// of them -- the block of +_applyInvocationsTo:window:matchingSelector:
// onlySystemInvocations:, read on Mac Catalyst 26.7, which -[UIView
// _applyAppearanceInvocations] asks with the view's own window. So the
// session's source is given a placeholder as it is made, which no view is
// ever in: from then on nothing of the guest's is applied in a window of the
// launcher's, nor to a view in no window. Each window of the guest's is added
// as it is adopted, and the views already in it are told their appearance is
// out of date, so that a setter made before the window was adopted reaches
// them at their next layout as it would have when they came into it. The end
// takes the windows back with the setters. A guest's view hung in a window of
// the launcher's has none of the guest's appearance.
//
// The placeholder, made and added: what keeps `source` to its windows from
// now. Nil where this UIKit cannot keep a source to windows.
static id appearanceSourceKeptToWindows(Class a, NSString* source) {
    SEL const add = sel_registerName("_addWindow:forSource:");
    SEL const remove = sel_registerName("_removeWindow:forSource:");
    SEL const windows = sel_registerName("_windowsForSource:");
    if (!a || !source || ![a respondsToSelector:add] || ![a respondsToSelector:remove] ||
        ![a respondsToSelector:windows])
        return nil;
    NSObject* placeholder = [[NSObject alloc] init];
    ((void (*)(id, SEL, id, id))objc_msgSend)((id)a, add, placeholder, source);
    return placeholder;
}

// `view` and every view under it, told that its appearance is to be applied
// again at its next layout.
static void appearanceAgainIn(UIView* view) {
    static SEL const again = sel_registerName("_invalidateAppearance");
    if ([view respondsToSelector:again]) ((void (*)(id, SEL))objc_msgSend)(view, again);
    for (UIView* sub in view.subviews) appearanceAgainIn(sub);
}

// `window` added to the windows `source` is applied in, and its views told.
static void appearanceSourceAlsoIn(Class a, NSString* source, UIView* window) {
    ((void (*)(id, SEL, id, id))objc_msgSend)((id)a, sel_registerName("_addWindow:forSource:"), window, source);
    appearanceAgainIn(window);
}

// The windows and the placeholder `source` was kept to, taken back.
static void appearanceSourceLetGo(Class a, NSString* source, id placeholder,
                                  const std::vector<void*>& windows) {
    SEL const remove = sel_registerName("_removeWindow:forSource:");
    for (void* w : windows) ((void (*)(id, SEL, id, id))objc_msgSend)((id)a, remove, (id)w, source);
    if (placeholder) ((void (*)(id, SEL, id, id))objc_msgSend)((id)a, remove, placeholder, source);
}

// The proxies of UITabBarItem and the other bar items, made again.
//
// A bar item is no view, and its proxy is one of its own
// (_UIBarItemAppearance): what is set on it goes to a proxy of each view
// class the item is drawn with (its _blindViewAppearances -- the button and
// the title's label), and those are in UIKit's tree. +_removeInvocationsForSource:
// takes a source's setters out of the tree and drops every proxy left with
// none -- but the bar item's proxy, which is kept in a tree of its own
// (+[_UIBarItemAppearance _rootAppearancesNode]) and never dropped, still
// holds the ones dropped. From the second session on, what a guest sets on
// [UITabBarItem appearance] is recorded on proxies no longer in the tree:
// nothing counts it, nothing takes it back, and the proxy's getters answer
// it for good (measured on Mac Catalyst 26.7: a second and a third session's
// title offset and font were what [UITabBarItem appearance] answered after
// each was taken back, and the tree held none of them). That is what the
// launcher's tab bar showed after an app that sets UITabBarItem's title
// offset and font had run twice -- the first session's were taken back, the
// second's were not -- and no session's end said it had taken any back.
//
// So each bar item proxy's view proxies are cleared of `source` (where there
// is one) wherever they are, and the bar item proxies are dropped, so that
// the next [UITabBarItem appearance] makes one whose view proxies are in the
// tree again. Done as a session begins, for what an earlier one left, and as
// it ends. Answers how many there were. Nothing published reaches a bar item
// proxy's view proxies or drops a proxy; see the note on the source above.
static void clearBarItemAppearances(id node, Class bar_items, Ivar blind, NSString* source, unsigned& proxies,
                                    int depth) {
    if (!node || depth > 16) return;
    if ([node isKindOfClass:bar_items]) {
        ++proxies;
        id views = blind ? object_getIvar(node, blind) : nil;
        static SEL const remove = sel_registerName("_removeInvocationsForSource:");
        if (source && [views conformsToProtocol:@protocol(NSFastEnumeration)]) {
            for (id view in (id<NSFastEnumeration>)views)
                if ([view respondsToSelector:remove]) ((void (*)(id, SEL, id))objc_msgSend)(view, remove, source);
        }
        return;
    }
    if (![node isKindOfClass:[NSMapTable class]]) return;
    for (id key in [[(NSMapTable*)node keyEnumerator] allObjects])
        clearBarItemAppearances([(NSMapTable*)node objectForKey:key], bar_items, blind, source, proxies, depth + 1);
}

static unsigned barItemAppearancesAfresh(NSString* source) {
    Class const bar_items = objc_getClass("_UIBarItemAppearance");
    SEL const root = sel_registerName("_rootAppearancesNode");
    if (!bar_items || ![bar_items respondsToSelector:root]) return 0;
    id tree = ((id (*)(id, SEL))objc_msgSend)((id)bar_items, root);
    if (![tree isKindOfClass:[NSMapTable class]]) return 0;
    unsigned proxies = 0;
    clearBarItemAppearances(tree, bar_items, class_getInstanceVariable(bar_items, "_blindViewAppearances"), source,
                            proxies, 0);
    [(NSMapTable*)tree removeAllObjects];
    return proxies;
}

// The launcher's own tab bars and what an appearance could have changed on
// them and their items, as they stood, with each bar's frame, the size of the
// view it is in and its titles (tabTitlesOf): one dictionary a bar.
//
// What UIKit applies stays where it was applied (see
// appearanceSourceKeptToWindows), and a bar can take an appearance's values
// by ways that are not the proxies' application to a view -- an appearance
// object UIKit made while the guest's values were current, the bar item
// proxy's getters -- and be laid out at a size a guest's category answered.
// So the launcher's tab bars are noted before the guest runs and put back
// after it, whatever reached them.
static id tabBarLookValue(id v) { return v ?: [NSNull null]; }

// The titles a tab bar shows, one a text: each button's label, its font's
// size and its frame in the bar's space. The floating bar holds two copies of
// its buttons; the first of each text is the one measured.
static UILabel* tabTitleIn(UIView* v, int depth) {
    if (depth > 4) return nil;
    for (UIView* s in v.subviews) {
        if (s.hidden) continue;
        if ([s isKindOfClass:[UILabel class]] && ((UILabel*)s).text.length) return (UILabel*)s;
        if (UILabel* found = tabTitleIn(s, depth + 1)) return found;
    }
    return nil;
}

static void tabTitlesIn(UIView* v, UIView* bar, NSMutableArray* out, NSMutableSet* seen, int depth) {
    if (depth > 8) return;
    for (UIView* s in v.subviews) {
        if (![s isKindOfClass:[UIControl class]]) {
            tabTitlesIn(s, bar, out, seen, depth + 1);
            continue;
        }
        UILabel* title = tabTitleIn(s, 0);
        if (!title || [seen containsObject:title.text]) continue;
        [seen addObject:title.text];
        [out addObject:@{
            @"text" : title.text,
            @"size" : @(title.font.pointSize),
            @"frame" : [NSValue valueWithCGRect:[title convertRect:title.bounds toView:bar]],
        }];
    }
}

static NSArray* tabTitlesOf(UITabBar* bar) {
    [bar layoutIfNeeded];
    NSMutableArray* out = [NSMutableArray array];
    tabTitlesIn(bar, bar, out, [NSMutableSet set], 0);
    return out;
}

static void noteTabBarLooks(UIView* v, NSMutableArray* noted) {
    if ([v isKindOfClass:[UITabBar class]]) {
        UITabBar* bar = (UITabBar*)v;
        const UIControlState states[] = {UIControlStateNormal, UIControlStateSelected, UIControlStateHighlighted,
                                         UIControlStateDisabled};
        NSMutableArray* items = [NSMutableArray array];
        for (UITabBarItem* item in bar.items) {
            NSMutableArray* titles = [NSMutableArray array];
            for (UIControlState state : states) [titles addObject:tabBarLookValue([item titleTextAttributesForState:state])];
            [items addObject:@{
                @"item" : item,
                @"titlePositionAdjustment" : [NSValue valueWithUIOffset:item.titlePositionAdjustment],
                @"imageInsets" : [NSValue valueWithUIEdgeInsets:item.imageInsets],
                @"titleTextAttributes" : titles,
                @"badgeColor" : tabBarLookValue(item.badgeColor),
                @"standardAppearance" : tabBarLookValue([[item.standardAppearance copy] autorelease]),
                @"scrollEdgeAppearance" : tabBarLookValue([[item.scrollEdgeAppearance copy] autorelease]),
            }];
        }
        [noted addObject:@{
            @"bar" : bar,
            @"tintColor" : tabBarLookValue(bar.tintColor),
            @"unselectedItemTintColor" : tabBarLookValue(bar.unselectedItemTintColor),
            @"barTintColor" : tabBarLookValue(bar.barTintColor),
            @"backgroundImage" : tabBarLookValue(bar.backgroundImage),
            @"shadowImage" : tabBarLookValue(bar.shadowImage),
            @"selectionIndicatorImage" : tabBarLookValue(bar.selectionIndicatorImage),
            @"standardAppearance" : tabBarLookValue([[bar.standardAppearance copy] autorelease]),
            @"scrollEdgeAppearance" : tabBarLookValue([[bar.scrollEdgeAppearance copy] autorelease]),
            @"items" : items,
            @"frame" : [NSValue valueWithCGRect:bar.frame],
            @"within" : [NSValue valueWithCGSize:bar.superview.bounds.size],
            @"titles" : tabTitlesOf(bar),
        }];
    }
    for (UIView* sub in v.subviews) noteTabBarLooks(sub, noted);
}

static NSArray* tabBarLooksIn(NSArray* roots) {
    NSMutableArray* noted = [NSMutableArray array];
    for (UIView* root in roots) noteTabBarLooks(root, noted);
    return noted;
}

// The titles `was` and `now` as text for the log, and whether every one has
// the same font and frame.
static bool tabTitlesSame(NSArray* was, NSArray* now, NSMutableString* said) {
    bool same = was.count == now.count;
    for (NSUInteger i = 0; i < std::max(was.count, now.count); ++i) {
        NSDictionary* a = i < was.count ? was[i] : nil;
        NSDictionary* b = i < now.count ? now[i] : nil;
        const CGRect fa = a ? [a[@"frame"] CGRectValue] : CGRectNull;
        const CGRect fb = b ? [b[@"frame"] CGRectValue] : CGRectNull;
        const bool one = a && b && [a[@"text"] isEqual:b[@"text"]] &&
                         fabs([a[@"size"] doubleValue] - [b[@"size"] doubleValue]) < 0.05 &&
                         fabs(fa.origin.x - fb.origin.x) < 0.5 && fabs(fa.origin.y - fb.origin.y) < 0.5 &&
                         fabs(fa.size.width - fb.size.width) < 0.5 && fabs(fa.size.height - fb.size.height) < 0.5;
        same = same && one;
        [said appendFormat:@"%s'%@' %.1fpt %.1f,%.1f %.1fx%.1f", i ? ", " : "", (a ?: b)[@"text"],
                           [(a ?: b)[@"size"] doubleValue], (a ? fa : fb).origin.x, (a ? fa : fb).origin.y,
                           (a ? fa : fb).size.width, (a ? fa : fb).size.height];
        if (!one && a && b)
            [said appendFormat:@" -> %.1fpt %.1f,%.1f %.1fx%.1f", [b[@"size"] doubleValue], fb.origin.x, fb.origin.y,
                               fb.size.width, fb.size.height];
        else if (!b)
            [said appendString:@" -> gone"];
    }
    return same;
}

// The bars `noted` put back where they differ, and every one made to take its
// appearance again from what UIKit now holds and laid out again; what was put
// back and how its titles stand, as text for the log.
//
// Laid out again because the size a bar was laid out at stays when what gave
// it is gone: a guest's category on -[UITabBar sizeThatFits:] answered the
// launcher's own bar too while the guest ran (it is the process's), and the
// launcher's bar, laid out behind the guest's window at the 54 points the app
// answered, kept them after the category was put back -- a capsule of 33, its
// titles squeezed small over its pictures, the same as the app's own bar. So
// this is done after the session has put back the methods it displaced, and
// the bar's owner -- its tab bar controller, else its superview -- is laid out
// again, which asks the bar its size again.
//
// A layout alone was not enough on iOS 27.3: on an iPhone Duo turned from
// folded to open while a guest ran, the launcher's bar was still 54 after it,
// and came right only when the posture changed again. Where the bar still is
// not as it was, its tab bar controller is made to decide its size afresh:
// told to hide it and to show it again, unanimated, which leaves it as shown
// or hidden as it was (SwiftUI's to decide). Of the public ways, that is the
// one that asks the bar its size again by the way a change of orientation
// does: on Mac Catalyst a change of the bar's visibility runs the
// controller's layout for the status bar and the orientation and asks
// -sizeThatFits: again, and a layout of its view, the status bar's or the
// home indicator's update, its additional safe area or its minimise
// behaviour runs no such layout (a layout of its view does ask again there,
// unlike on iOS 27.3; see tests/checks/objc_standins.py,
// check_the_launchers_tab_bar_is_sized_again_after_the_session). Where it
// still is not as it was and its owner is the size it was, the bar is given
// the frame it had.
static NSString* tabBarLooksPutBack(NSArray* noted) {
    NSMutableArray* changed = [NSMutableArray array];
    const UIControlState states[] = {UIControlStateNormal, UIControlStateSelected, UIControlStateHighlighted,
                                     UIControlStateDisabled};
    auto same = [](id now, id was) {
        id const n = now ?: [NSNull null];
        return n == was || [n isEqual:was];
    };
    auto back = [](id was) { return was == [NSNull null] ? nil : was; };
    for (NSDictionary* look in noted) {
        UITabBar* bar = look[@"bar"];
        NSMutableArray* what = [NSMutableArray array];
        if (!same(bar.tintColor, look[@"tintColor"])) {
            bar.tintColor = back(look[@"tintColor"]);
            [what addObject:@"tintColor"];
        }
        if (!same(bar.unselectedItemTintColor, look[@"unselectedItemTintColor"])) {
            bar.unselectedItemTintColor = back(look[@"unselectedItemTintColor"]);
            [what addObject:@"unselectedItemTintColor"];
        }
        if (!same(bar.barTintColor, look[@"barTintColor"])) {
            bar.barTintColor = back(look[@"barTintColor"]);
            [what addObject:@"barTintColor"];
        }
        if (!same(bar.backgroundImage, look[@"backgroundImage"])) {
            bar.backgroundImage = back(look[@"backgroundImage"]);
            [what addObject:@"backgroundImage"];
        }
        if (!same(bar.shadowImage, look[@"shadowImage"])) {
            bar.shadowImage = back(look[@"shadowImage"]);
            [what addObject:@"shadowImage"];
        }
        if (!same(bar.selectionIndicatorImage, look[@"selectionIndicatorImage"])) {
            bar.selectionIndicatorImage = back(look[@"selectionIndicatorImage"]);
            [what addObject:@"selectionIndicatorImage"];
        }
        if (!same(bar.standardAppearance, look[@"standardAppearance"])) [what addObject:@"standardAppearance"];
        if (!same(bar.scrollEdgeAppearance, look[@"scrollEdgeAppearance"])) [what addObject:@"scrollEdgeAppearance"];
        NSUInteger index = 0;
        for (NSDictionary* was in look[@"items"]) {
            UITabBarItem* item = was[@"item"];
            const UIOffset o = [was[@"titlePositionAdjustment"] UIOffsetValue];
            if (!UIOffsetEqualToOffset(item.titlePositionAdjustment, o)) {
                [what addObject:[NSString stringWithFormat:@"item %lu titlePositionAdjustment %.1f,%.1f",
                                                           (unsigned long)index, item.titlePositionAdjustment.horizontal,
                                                           item.titlePositionAdjustment.vertical]];
                item.titlePositionAdjustment = o;
            }
            const UIEdgeInsets insets = [was[@"imageInsets"] UIEdgeInsetsValue];
            if (!UIEdgeInsetsEqualToEdgeInsets(item.imageInsets, insets)) {
                [what addObject:[NSString stringWithFormat:@"item %lu imageInsets", (unsigned long)index]];
                item.imageInsets = insets;
            }
            NSArray* titles = was[@"titleTextAttributes"];
            for (size_t s = 0; s < 4; ++s) {
                NSDictionary* now = [item titleTextAttributesForState:states[s]];
                if (same(now, titles[s])) continue;
                UIFont* font = now[NSFontAttributeName];
                [what addObject:[NSString stringWithFormat:@"item %lu titleTextAttributes for state %lu%@",
                                                           (unsigned long)index, (unsigned long)states[s],
                                                           font ? [NSString stringWithFormat:@" (%.1f points)",
                                                                                             font.pointSize]
                                                                : @""]];
                [item setTitleTextAttributes:back(titles[s]) forState:states[s]];
            }
            if (!same(item.badgeColor, was[@"badgeColor"])) {
                item.badgeColor = back(was[@"badgeColor"]);
                [what addObject:[NSString stringWithFormat:@"item %lu badgeColor", (unsigned long)index]];
            }
            if (!same(item.standardAppearance, was[@"standardAppearance"])) {
                item.standardAppearance = back(was[@"standardAppearance"]);
                [what addObject:[NSString stringWithFormat:@"item %lu standardAppearance", (unsigned long)index]];
            }
            if (!same(item.scrollEdgeAppearance, was[@"scrollEdgeAppearance"])) {
                item.scrollEdgeAppearance = back(was[@"scrollEdgeAppearance"]);
                [what addObject:[NSString stringWithFormat:@"item %lu scrollEdgeAppearance", (unsigned long)index]];
            }
            ++index;
        }
        // The bar's appearances last, given whole as they were -- a copy of
        // what was noted, whether or not it changed -- which makes the bar lay
        // its items out again from what is now true of them; and its views
        // told their appearance is out of date.
        bar.standardAppearance = back([[look[@"standardAppearance"] copy] autorelease]);
        if (look[@"scrollEdgeAppearance"] != [NSNull null] || bar.scrollEdgeAppearance)
            bar.scrollEdgeAppearance = back([[look[@"scrollEdgeAppearance"] copy] autorelease]);
        appearanceAgainIn(bar);
        // Its size asked again, by the one that lays it out.
        UITabBarController* controller = nil;
        for (UIResponder* r = bar.nextResponder; r && !controller; r = r.nextResponder) {
            if ([r isKindOfClass:[UITabBarController class]] && ((UITabBarController*)r).tabBar == bar)
                controller = (UITabBarController*)r;
        }
        UIView* owner = controller ? controller.view : bar.superview;
        [bar invalidateIntrinsicContentSize];
        [bar setNeedsLayout];
        [bar.superview setNeedsLayout];
        [owner setNeedsLayout];
        [owner layoutIfNeeded];
        [bar.superview layoutIfNeeded];
        [bar layoutIfNeeded];
        const CGRect frame = [look[@"frame"] CGRectValue];
        auto as_it_was = [&] { return CGRectEqualToRect(CGRectIntegral(bar.frame), CGRectIntegral(frame)); };
        auto at = [](CGRect r) {
            return [NSString stringWithFormat:@"%.1f,%.1f %.1fx%.1f", r.origin.x, r.origin.y, r.size.width,
                                              r.size.height];
        };
        if (!as_it_was()) {
            NSMutableString* how = [NSMutableString stringWithFormat:@"frame laid out again at %@", at(bar.frame)];
            // Its size decided afresh by its tab bar controller; see above.
            if (!controller) {
                [how appendString:@" (no tab bar controller to size it again)"];
            } else if (@available(iOS 18.0, *)) {
                const BOOL hidden = controller.isTabBarHidden;
                [UIView performWithoutAnimation:^{
                    [controller setTabBarHidden:!hidden animated:NO];
                    [controller.view layoutIfNeeded];
                    [controller setTabBarHidden:hidden animated:NO];
                    [controller.view layoutIfNeeded];
                }];
                const BOOL now = controller.isTabBarHidden;
                [how appendFormat:@" -> sized again by its tab bar controller, which hid it and showed it again "
                                  @"(%@): %@",
                                  now == hidden ? (now ? @"left hidden, as it was" : @"left shown, as it was")
                                                : (now ? @"now hidden, it was shown" : @"now shown, it was hidden"),
                                  at(bar.frame)];
            } else {
                [how appendString:@" (its tab bar controller cannot be told to size it again before iOS 18)"];
            }
            // And the frame it had, where it still is not as it was and its
            // owner is the size it was.
            if (!as_it_was()) {
                if (bar.superview && CGSizeEqualToSize(bar.superview.bounds.size, [look[@"within"] CGSizeValue])) {
                    bar.frame = frame;
                    [bar layoutIfNeeded];
                    [how appendFormat:@" -> given the frame it had, its window the size it was: %@", at(bar.frame)];
                } else {
                    [how appendString:@" (its window is another size)"];
                }
            }
            [what addObject:how];
        }
        NSMutableString* titles = [NSMutableString string];
        const bool same = tabTitlesSame(look[@"titles"], tabTitlesOf(bar), titles);
        [changed addObject:[NSString stringWithFormat:@"%@%@titles %@ %@", [what componentsJoinedByString:@", "],
                                                      what.count ? @"; " : @"",
                                                      same ? @"as before the session:" : @"before -> after:", titles]];
    }
    return [changed componentsJoinedByString:@"; "];
}

// The root views of the host's own windows: every window of every scene, but
// for `except`.
static NSArray* launcherWindows(const std::vector<void*>& except) {
    NSMutableArray* roots = [NSMutableArray array];
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            if (std::find(except.begin(), except.end(), (void*)w) == except.end()) [roots addObject:w];
        }
    }
    return roots;
}
#endif

void ObjCBridge::beginGuestAppearance() {
#if TARGET_OS_IPHONE
    Class a = objc_getClass("_UIAppearance");
    SEL current = sel_registerName("_currentAppearanceSource");
    SEL set = sel_registerName("_setCurrentAppearanceSource:");
    SEL remove = sel_registerName("_removeInvocationsForSource:");
    if (!a || ![a respondsToSelector:current] || ![a respondsToSelector:set] ||
        ![a respondsToSelector:remove]) {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: UIKit has no appearance sources here; a guest's "
                  @"appearance customisations will outlive its session");
        }
        return;
    }
    appearance_before_ = [((id(*)(id, SEL))objc_msgSend)((id)a, current) retain];
    appearance_source_ = [[NSString alloc] initWithFormat:@"ios32 session %llu",
                                                          (unsigned long long)serial_];
    ((void (*)(id, SEL, id))objc_msgSend)((id)a, set, (id)appearance_source_);
    // Applied in the guest's windows only; see appearanceSourceKeptToWindows.
    appearance_placeholder_ = appearanceSourceKeptToWindows(a, (NSString*)appearance_source_);
    if (!appearance_placeholder_) {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: UIKit cannot keep an appearance source to windows here; a "
                  @"guest's appearance customisations reach the launcher's views while it runs");
        }
    }
    // Bar item proxies made again, so that what the guest sets on them is in
    // UIKit's tree; see barItemAppearancesAfresh.
    barItemAppearancesAfresh(nil);
    // And the launcher's own tab bars as they stand, to be put back as they
    // were; see tabBarLooksIn. Sessions are made on the main thread.
    if ([NSThread isMainThread])
        appearance_launcher_bars_ = [tabBarLooksIn(launcherWindows(guest_windows_)) retain];
#endif
}

// A window of the guest's, adopted: one the session's appearance is applied
// in. See appearanceSourceKeptToWindows.
void ObjCBridge::keepGuestAppearanceIn(void* window) {
#if TARGET_OS_IPHONE
    if (!window || !appearance_source_ || !appearance_placeholder_) return;
    if (std::find(appearance_windows_.begin(), appearance_windows_.end(), window) != appearance_windows_.end())
        return;
    appearance_windows_.push_back(window);
    appearanceSourceAlsoIn(objc_getClass("_UIAppearance"), (NSString*)appearance_source_, (UIView*)window);
#else
    (void)window;
#endif
}

// And one that is on its way out, which UIKit holds for as long as it is one.
void ObjCBridge::endGuestAppearanceIn(void* window) {
#if TARGET_OS_IPHONE
    const auto it = std::find(appearance_windows_.begin(), appearance_windows_.end(), window);
    if (it == appearance_windows_.end()) return;
    appearance_windows_.erase(it);
    appearanceSourceLetGo(objc_getClass("_UIAppearance"), (NSString*)appearance_source_, nil, {window});
#else
    (void)window;
#endif
}

void ObjCBridge::endGuestAppearance() {
#if TARGET_OS_IPHONE
    if (!appearance_source_) return;
    Class a = objc_getClass("_UIAppearance");
    NSString* ours = (NSString*)appearance_source_;
    ((void (*)(id, SEL, id))objc_msgSend)((id)a, sel_registerName("_removeInvocationsForSource:"),
                                          (id)appearance_source_);
    ((void (*)(id, SEL, id))objc_msgSend)((id)a, sel_registerName("_setCurrentAppearanceSource:"),
                                          (id)appearance_before_);
    appearanceSourceLetGo(a, ours, (id)appearance_placeholder_, appearance_windows_);
    appearance_windows_.clear();
    [(id)appearance_placeholder_ release];
    appearance_placeholder_ = nullptr;
    appearance_bar_items_ = barItemAppearancesAfresh(ours);
    [(id)appearance_source_ release];
    [(id)appearance_before_ release];
    appearance_source_ = appearance_before_ = nullptr;
#endif
}

// The launcher's tab bars put back, and said once a session: what had changed
// on them, how their titles stand against before the session, and what UIKit
// still holds of the appearance. Called by shutdown after it has put back the
// framework methods the guest displaced, because a bar is laid out again from
// them (see tabBarLooksPutBack), and by a session that never reached it.
void ObjCBridge::putLauncherTabBarsBack() {
#if TARGET_OS_IPHONE
    if (!appearance_launcher_bars_) return;
    if ([NSThread isMainThread]) {
        NSArray* noted = (NSArray*)appearance_launcher_bars_;
        NSString* put_back = tabBarLooksPutBack(noted);
        NSMutableArray* before = [NSMutableArray array];
        for (NSDictionary* look in noted) [before addObject:look[@"bar"]];
        NSMutableArray* newer = [NSMutableArray array];
        for (NSDictionary* look in tabBarLooksIn(launcherWindows(guest_windows_))) {
            if ([before indexOfObjectIdenticalTo:look[@"bar"]] != NSNotFound) continue;
            UITabBarItem* item = [(NSArray*)look[@"items"] firstObject][@"item"];
            UIFont* font = [item titleTextAttributesForState:UIControlStateNormal][NSFontAttributeName];
            [newer addObject:[NSString stringWithFormat:@"one made during it, its first item's title offset %.1f "
                                                        @"and font %@",
                                                        item.titlePositionAdjustment.vertical,
                                                        font ? [NSString stringWithFormat:@"%.1f", font.pointSize]
                                                             : @"UIKit's"]];
            UITabBar* bar = look[@"bar"];
            bar.standardAppearance = [[bar.standardAppearance copy] autorelease];
            appearanceAgainIn(bar);
            [bar setNeedsLayout];
            [bar.superview setNeedsLayout];
        }
        NSLog(@"ios32: the launcher's tab bars after the session: %lu noted: %@%@; %u bar item proxies made "
              @"again",
              (unsigned long)noted.count, put_back.length ? put_back : @"none",
              newer.count ? [@"; " stringByAppendingString:[newer componentsJoinedByString:@"; "]] : @"",
              appearance_bar_items_);
    }
    [(id)appearance_launcher_bars_ release];
    appearance_launcher_bars_ = nullptr;
#endif
}

// The launcher's UIApplication settings that a guest's sends change, noted
// before the guest runs and put back when it has gone.
//
// A guest's UIApplication is the launcher's: -setIdleTimerDisabled:YES, which
// a game sends so the screen stays on while it is played, turned the
// launcher's idle timer off, and nothing turned it back on. On a device the
// setting was the app's and went with it to the background.
void ObjCBridge::noteLauncherSettings() {
#if TARGET_OS_IPHONE
    if (![NSThread isMainThread]) return;
    UIApplication* app = UIApplication.sharedApplication;
    if (!app) return;
    launcher_idle_timer_disabled_ = app.idleTimerDisabled;
    launcher_settings_noted_ = true;
#endif
}

void ObjCBridge::restoreLauncherSettings() {
#if TARGET_OS_IPHONE
    if (!launcher_settings_noted_ || ![NSThread isMainThread]) return;
    launcher_settings_noted_ = false;
    UIApplication* app = UIApplication.sharedApplication;
    if (app.idleTimerDisabled != launcher_idle_timer_disabled_) {
        NSLog(@"ios32: the guest left the idle timer %s; %s again, as the launcher had it",
              app.idleTimerDisabled ? "disabled" : "enabled",
              launcher_idle_timer_disabled_ ? "disabled" : "enabled");
        app.idleTimerDisabled = launcher_idle_timer_disabled_;
    }
#endif
}

void ObjCBridge::letGoOfNamedImages() {
    std::unordered_map<std::string, void*> kept;
    {
        const BridgeSection section(*this);
        kept.swap(named_images_);
    }
    for (const auto& [file, image] : kept) [(id)image release];
}

void* ObjCBridge::theSameAgain(const char* question, void* answer) {
    if (!answer) return nullptr;
    void*& kept = kept_answers_[question];
    if (kept && [(id)kept isEqual:(id)answer]) return kept;
    [(id)kept autorelease];
    return kept = (void*)[(id)answer retain];
}

#if TARGET_OS_IPHONE
size_t dropModalQueues();  // run_loop_chrome.mm
#endif

void ObjCBridge::shutdown() {
    // Whether or not the guest was told it is going away -- abandonSession
    // does not tell it -- from here the main thread is in the teardown. See
    // runOnMainThread, which stops waiting for it.
    going_away_.store(true, std::memory_order_relaxed);
    // Before anything else, because the teardown below disturbs the guest's
    // own object graph -- a window going off screen releases the views under
    // it, and a guest object reached through its dealloc would otherwise find
    // a session still willing to run it.
    shut_down_ = true;
    // Before the threads, because it is the one that reports on them and it
    // takes nothing they could be holding.
    stopStallWatch();
    // The run loops guest code is turning on threads of its own, stopped
    // before the hosted threads are waited for, because a hosted thread whose
    // body is one of those loops is one of the threads that wait is for. See
    // turnGuestRunLoop.
    stopGuestRunLoops();
    // Any that have host threads are stopped and waited for first, and with
    // nothing held. Everything below this line disturbs state a running guest
    // thread reads -- the object graph, the run loop sources, the open files
    // -- and `done` alone does not stop a thread that is not asking the pump
    // for permission to run.
    stopHostedThreads();
    // The threads stop where they are. Their interpreters and guest stacks are
    // not freed: a callback already in flight can still reach this bridge, and
    // finding an empty thread list is survivable in a way that finding freed
    // memory is not.
    for (GuestThread& t : threads_) t.done = true;
    // And with them the record of which queues had one out. Nothing will run
    // a successor now, so a queue left marked busy would only make
    // queueRunnable answer no for the rest of a session that is over.
    queue_out_.clear();
    // Nor anything it was watching.
    for (auto& source : dispatch_sources_) source.second.watch.reset();
    notify_watches_.clear();
    ended_watches_.clear();
    libc_.endNotifications();
    blocks_out_.clear();
    ended_unjoined_.clear();
    spare_identities_.clear();
    // What the session's blocks came to, where IOS32_BLOCKDEBUG asks; and the
    // releases still waiting for a pump there will not be, dropped with the
    // guest memory they name. See block_counts.mm.
    if (blocksCounted() && blockDebug())
        NSLog(@"ios32: at the session's end, %s", guestBlockCountsLine().c_str());
    {
        std::lock_guard<std::mutex> held(deferred_block_mutex_);
        deferred_block_releases_.clear();
        deferred_block_waiting_.store(false, std::memory_order_release);
    }

    // Anything the guest left on a run loop goes on calling its target for as
    // long as it is scheduled, and the target is a guest object whose methods
    // trampoline into a session that is over. Left running they would also
    // keep the old guest's frame loop competing with the next one's.
    for (void* src : scheduled_sources_) {
        [(id)src performSelector:@selector(invalidate)];
        [(id)src release];
    }
    scheduled_sources_.clear();
    // And every perform the guest asked for later, for the same reason and
    // one more: it holds its target, and a delayed -release would give back a
    // reference the teardown below gives back for the guest. See
    // noteDelayedPerform. On the main thread, whose run loop the guest's main
    // thread queued them on.
    if (const size_t cancelled = cancelDelayedPerforms())
        NSLog(@"ios32: cancelled the delayed performs pending for %zu target(s)", cancelled);
#if TARGET_OS_IPHONE
    // And every modal change still waiting for the one before it.
    if (const size_t dropped = dropModalQueues())
        NSLog(@"ios32: dropped %zu modal change(s) that waited their turn", dropped);
#endif
    // The remote-command handlers that stood in for the guest's targets: the
    // command centre outlives the session, and a handler left on it would send
    // the next song's play button to an object that is gone.
    for (const auto& [command, token] : remote_command_handlers_) {
        ((void (*)(id, SEL, id))objc_msgSend)((id)command, sel_registerName("removeTarget:"),
                                              (id)token);
        [(id)token release];
        [(id)command release];
    }
    remote_command_handlers_.clear();
    letGoOfNamedImages();
    for (const auto& [question, answer] : kept_answers_) [(id)answer release];
    kept_answers_.clear();
    // The appearance proxies are the process's too. See beginGuestAppearance.
    endGuestAppearance();
    // And the application's own settings. See noteLauncherSettings.
    restoreLauncherSettings();
    // And so is the URL protocol list; see the registerClass: case.
    for (void* cls : url_protocols_) [NSURLProtocol unregisterClass:(Class)cls];
    if (!url_protocols_.empty()) {
        NSLog(@"ios32: unregistered the %zu URL protocol class(es) the guest registered",
              url_protocols_.size());
    }
    url_protocols_.clear();
    // And the CoreFoundation objects whose callout is guest code, for the same
    // reason; see case 138. Those still there, each held while it is asked: a
    // timer nothing but its run loop has goes at its invalidation, and its
    // end takes it off the list; see forgetHandle.
    std::vector<CFTypeRef> callout_objects;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        for (const void* o : cf_callout_objects_) callout_objects.push_back(CFRetain(o));
        cf_callout_objects_.clear();
    }
    for (CFTypeRef o : callout_objects) {
        const CFTypeID t = CFGetTypeID(o);
        if (t == CFRunLoopTimerGetTypeID()) CFRunLoopTimerInvalidate((CFRunLoopTimerRef)o);
        else if (t == CFRunLoopObserverGetTypeID()) CFRunLoopObserverInvalidate((CFRunLoopObserverRef)o);
        else if (t == CFFileDescriptorGetTypeID()) CFFileDescriptorInvalidate((CFFileDescriptorRef)o);
        CFRelease(o);
    }
    // The display link went with them, so the selector it called and the flag
    // that says one of its calls is in flight are this session's too. A flag
    // left set would drop every frame of the next app.
    forgetDisplayTick();

    // Every exchange the guest made on a framework class, undone, latest
    // first -- before anything else is put back, because each one was made
    // after the category and the tweak beneath it. A framework class outlives
    // the session, so an exchange left standing is the starting point of the
    // next launch. That launch re-aims its category's trampoline over the
    // swapped-in original, and both methods then answer with the one
    // trampoline. A guest that swaps -[UIViewController dealloc] with a method
    // of its own exchanges, relaunched, that trampoline with itself, and the
    // method's send of its own name recurses off the end of the stack on the
    // first controller it releases.
    //
    // Each on the implementations it left there, so what standAsDeclared put
    // in their place after it goes first.
    const auto stoodBefore = [&](size_t exchanges) {
        for (; !restood_.empty() && restood_.back().exchanges >= exchanges; restood_.pop_back())
            method_setImplementation((Method)restood_.back().method, (IMP)restood_.back().was);
    };
    for (size_t i = host_exchanges_.size(); i > 0; --i) {
        stoodBefore(i);
        method_exchangeImplementations((Method)host_exchanges_[i - 1].first,
                                       (Method)host_exchanges_[i - 1].second);
    }
    stoodBefore(0);
    if (!host_exchanges_.empty()) {
        NSLog(@"ios32: undid %zu exchange(s) the guest made on framework methods",
              host_exchanges_.size());
    }
    host_exchanges_.clear();

    // And every framework method a tweak displaced, put back.
    //
    // A class the guest merely wrote a category on keeps the addition: nothing
    // outside the guest sends a selector the guest invented, so a stale
    // trampoline there is never entered. A replacement is the opposite case --
    // -[CADisplayLink setFrameInterval:] is sent by the next app and by UIKit
    // itself -- and leaving one installed points the whole process at guest
    // code belonging to a session that has ended. The original is still on the
    // class under the alias %orig reaches it by, so putting it back is a copy.
    for (const auto& hooked : host_hooks_) {
        auto alias = g_hook_aliases.find(hooked);
        if (alias == g_hook_aliases.end()) continue;
        Method now = class_getInstanceMethod((Class)hooked.first,
                                             (SEL)hooked.second);
        Method was = class_getInstanceMethod(
            (Class)hooked.first, sel_registerName(alias->second.c_str()));
        if (now && was) method_setImplementation(now, method_getImplementation(was));
    }
    if (!host_hooks_.empty()) {
        NSLog(@"ios32: put %zu framework method(s) a tweak displaced back",
              host_hooks_.size());
    }
    // And where most of a large count was, which the count alone does not say.
    // Every one of them spends a trap, and the session has 8192. A guest's
    // launch can put back thousands where a few hundred is usual, eight on each
    // of hundreds of its own classes: the eight application delegate methods,
    // which Firebase swizzles into every class class_conformsToProtocol says
    // yes for.
    if (host_hooks_.size() > 1000) {
        std::unordered_map<const void*, size_t> by_class;
        for (const auto& hooked : host_hooks_) ++by_class[hooked.first];
        std::vector<std::pair<size_t, const void*>> most;
        for (const auto& [cls, n] : by_class) most.push_back({n, cls});
        std::sort(most.begin(), most.end(), [](const auto& x, const auto& y) { return x.first > y.first; });
        std::string top;
        for (size_t i = 0; i < most.size() && i < 4; ++i) {
            if (i) top += ", ";
            top += class_getName((Class)most[i].second);
            top += " " + std::to_string(most[i].first);
        }
        size_t guests = 0;
        for (const auto& [cls, n] : by_class)
            if (isSynthesisedClass(class_isMetaClass((Class)cls)
                                       ? (const void*)objc_getClass(class_getName((Class)cls))
                                       : cls))
                ++guests;
        std::string sels;
        for (const auto& hooked : host_hooks_) {
            if (hooked.first != most.front().second) continue;
            if (!sels.empty()) sels += " ";
            sels += class_isMetaClass((Class)hooked.first) ? "+" : "-";
            sels += sel_getName((SEL)hooked.second);
        }
        NSLog(@"ios32:   over %zu classes, %zu of them the guest's own; most on %s; on the "
              @"first, %s",
              by_class.size(), guests, top.c_str(), sels.c_str());
    }
    host_hooks_.clear();

    // And every framework method a plain category displaced, for the same
    // reason and with the same copy. The comment above used to say a category
    // could be left, because nothing outside the guest sends a selector the
    // guest invented -- which is true of an invented selector and false of a
    // taken-over one. A guest that writes a category on -[UITabBar
    // sizeThatFits:] and ends leaves the next app in the process a tab bar
    // whose size is asked of a session that has ended, and its items come up
    // out of place. -[NSString containsString:] is the same shape, and that one
    // Foundation itself sends.
    size_t put_back = 0;
    for (const auto& d : category_displaced_) {
        Method now = class_getInstanceMethod((Class)d.cls, (SEL)d.sel);
        if (!now || method_getImplementation(now) == (IMP)d.was) continue;
        method_setImplementation(now, (IMP)d.was);
        ++put_back;
    }
    if (put_back) {
        NSLog(@"ios32: put %zu framework method(s) a category displaced back",
              put_back);
    }
    category_displaced_.clear();

    // And last, each framework method set to what it was when the session
    // first touched it. The two passes above replay their own lists and are
    // right for a method touched one way; one touched both ways -- exchanged,
    // then replaced -- came out of them crossed. See session_before_. The
    // class's own Method, not class_getInstanceMethod's, which would be a
    // superclass's where the class has none of its own.
    size_t crossed = 0;
    for (const auto& d : session_before_) {
        unsigned n = 0;
        Method* list = class_copyMethodList((Class)d.cls, &n);
        Method own = nullptr;
        for (unsigned i = 0; i < n && !own; ++i)
            if (method_getName(list[i]) == (SEL)d.sel) own = list[i];
        free(list);
        if (!own || method_getImplementation(own) == (IMP)d.was) continue;
        method_setImplementation(own, (IMP)d.was);
        ++crossed;
    }
    if (crossed) {
        NSLog(@"ios32: %zu framework method(s) were not where the session found "
              @"them after the exchanges and categories were undone; set back",
              crossed);
    }
    session_before_.clear();

    // And the launcher's tab bars, laid out again now that the methods above
    // are the framework's again; see putLauncherTabBarsBack.
    putLauncherTabBarsBack();

    // And anything the guest asked the network for.
    //
    // This is the crash the user sees as "the emulator itself went", and it
    // is not the guest's: CFNetwork runs a connection's state machine on its
    // own queues, calls the delegate from a dispatch worker, and goes on
    // doing both long after the session that started the request has ended.
    // The log shows the shape exactly -- a run of "guest
    // connection:willSendRequest:redirectResponse: FAILED: the guest has
    // stopped", and then a fatal signal 11 inside CFNetwork itself, twelve
    // frames under libdispatch with nothing of this process's own above it.
    // Refusing the callback is not enough: the delegate is an object this
    // side made for a guest that is gone, and by then so is the request
    // graph behind it.
    //
    // So the work is stopped rather than merely declined -- the same bargain
    // -[Ios32WebView ios32Retire] makes, one framework along. -cancel is
    // what an NSURLConnection and a session task answer;
    // -invalidateAndCancel is an NSURLSession's, and it also drops the
    // session's reference to the delegate, which is the reference that
    // outlives everything else.
    for (void* work : network_work_) {
        id w = (id)work;
        if ([w respondsToSelector:@selector(invalidateAndCancel)])
            [w performSelector:@selector(invalidateAndCancel)];
        else if ([w respondsToSelector:@selector(cancel)])
            [w performSelector:@selector(cancel)];
        [w release];
    }
    network_work_.clear();

    // And anything the guest left registered with the scene, which is the same
    // hazard by another route -- see -[Ios32WebView ios32Retire], where the
    // crash that this prevents is written down.
#if TARGET_OS_IPHONE
    Ios32RetireWebViews();
    Ios32RetireTextViews();
    // Same hazard, plainer symptom: an alert is presented on the launcher's
    // scene and outlives the guest that raised it.
    Ios32DismissAlerts();
#endif

    // What the guest entered into a register the process keeps, taken back out
    // while its objects are still there to be named. This is the one thing a
    // session leaves behind that the next one cannot survive: the notification
    // centre is a singleton, it holds its observers weakly, and the window they
    // live in is emptied when the next app loads. The second app's first
    // `postNotificationName:` then walks the registrar, reaches an observer
    // whose page is no longer readable, and faults inside libobjc -- where the
    // guest fault handler cannot help, because nothing about it is the guest.
    std::vector<Registration> registered;
    {
        std::lock_guard<std::mutex> held(registrations_mutex_);
        registered.swap(registrations_);
        registered_observers_.clear();
    }
    // Each off its registrar where that is still there; see endRegistration.
    for (const Registration& r : registered) endRegistration(r, true);
    // The host's own, made in observeAppLifecycle. Same singleton and the same
    // consequence: a block left in the notification centre reads this
    // session's launched_delegate_ for the rest of the process.
    for (void* token : lifecycle_observers_) {
        [[NSNotificationCenter defaultCenter] removeObserver:(id)token];
        [(id)token release];
    }
    lifecycle_observers_.clear();
    // And the keyboard's own centre, with whatever of the guest's is still in it.
    [(NSNotificationCenter*)std::exchange(keyboard_centre_, nullptr) release];
#if TARGET_OS_IPHONE
    // And a resign held from this guest for a system prompt its iOS never
    // showed, with the calls of its observers held beside it: the next guest
    // never heard that resign and is told the active. See endAppEventHold.
    endAppEventHold();
#endif

    // Pools the guest opened and never closed -- main()'s own is the usual one
    // and closing it is the app exiting, which is what just happened. Forgotten
    // rather than popped: this side cannot know what the host has pushed above
    // them since, and a pop takes everything above its token with it. What is
    // left behind is one pool frame per session and whatever it holds, which
    // the handle table was holding anyway; popping wrongly costs the process.
    // The trap histogram, before the session's counts go out of scope. Costs
    // nothing when IOS32_SYMHIST is unset, which is how it ships.
    reportSymbolHistogram();

    if (!guestPoolStack().empty()) {
        NSLog(@"ios32: %zu autorelease pool%s left open by the guest on this "
              @"thread",
              guestPoolStack().size(),
              guestPoolStack().size() == 1 ? "" : "s");
        guestPoolStack().clear();
    }
    {
        std::lock_guard<std::mutex> lock(guest_pools_mutex_);
        guest_pools_.clear();
        drained_pools_.clear();
        drained_pool_order_.clear();
    }
    {
        std::lock_guard<std::mutex> lock(g_fresh_mu);
        g_fresh_controllers.clear();
        g_fresh_count.store(0, std::memory_order_relaxed);
    }

    // The idle machinery belongs to this session and to no other: an observer
    // that lends the run loop's spare time to the guest's queued work, and the
    // timer that wakes it for a parked thread's deadline. The run loop holds both for as long as they
    // are installed, so a session that did not take its own back out would
    // leave one of each behind on every launch.
    if (idle_observer_) {
        CFRunLoopObserverInvalidate(static_cast<CFRunLoopObserverRef>(idle_observer_));
        CFRelease(static_cast<CFRunLoopObserverRef>(idle_observer_));
        idle_observer_ = nullptr;
    }
    if (transient_observer_) {
        CFRunLoopObserverInvalidate(static_cast<CFRunLoopObserverRef>(transient_observer_));
        CFRelease(static_cast<CFRunLoopObserverRef>(transient_observer_));
        transient_observer_ = nullptr;
    }
    if (rests_observer_) {
        CFRunLoopObserverInvalidate(static_cast<CFRunLoopObserverRef>(rests_observer_));
        CFRelease(static_cast<CFRunLoopObserverRef>(rests_observer_));
        rests_observer_ = nullptr;
    }
    // The vsync top-up goes with it, and for the stronger reason: it runs
    // guest code, and a timer that outlived the session would run it in an
    // address space the next guest owns.
    if (vsync_timer_) {
        CFRunLoopTimerInvalidate(static_cast<CFRunLoopTimerRef>(vsync_timer_));
        CFRelease(static_cast<CFRunLoopTimerRef>(vsync_timer_));
        vsync_timer_ = nullptr;
    }
    if (idle_timer_) {
        CFRunLoopTimerInvalidate(static_cast<CFRunLoopTimerRef>(idle_timer_));
        CFRelease(static_cast<CFRunLoopTimerRef>(idle_timer_));
        idle_timer_ = nullptr;
    }

#if TARGET_OS_IPHONE
    // The main nib's owners outlive the session (see mainNibOwners); what they
    // forward outlets to does not.
    for (Ios32NibOwner* owner in mainNibOwners()) owner.application = nil;

    // The camera, which nothing else stops. The guest's AVCaptureSession is
    // retained by the handle table like everything else it was handed, so a
    // session that ended with the camera on left it on -- orange dot, battery
    // and all -- for the rest of the process, and the next app to open one
    // would be asking for a device this process is still holding.
    //
    // Ahead of the audio below rather than after the windows, because a
    // capture session with a microphone input in it holds the audio session
    // too, and setActive:NO is refused while anything is still running on it.
    // The block -stopRunning costs is not a frame anybody is waiting on:
    // the launcher slides the guest off screen before it calls +stop, and
    // nothing done in here reaches the display until this returns anyway.
    //
    // The delegate comes off first so that no frame arrives during the stop,
    // and the shim is disarmed rather than released: AVFoundation's queue may
    // be inside it this instant, which is the same reason the bridge itself is
    // never deleted.
    if (AVCaptureVideoDataOutput* output =
            [(AVCaptureVideoDataOutput*)namedRetained(&camera_output_) autorelease])
        [output setSampleBufferDelegate:nil queue:nil];
    if (camera_shim_) ((Ios32CaptureShim*)camera_shim_).objcBridge = nullptr;
    // Only a session that is running, and inside a @try. A guest whose
    // configuration failed half way -- an -addInput: that raised between
    // -beginConfiguration and -commitConfiguration -- leaves the session
    // mid-configuration, and -stopRunning on it raises; nothing above this
    // catches, so the raise ended the launcher at the stop. The session was
    // noted at the guest's -startRunning, which raised as well and never ran.
    if (AVCaptureSession* s = [(AVCaptureSession*)namedRetained(&camera_session_) autorelease]) {
        @try {
            if (s.isRunning) [s stopRunning];
        } @catch (NSException* e) {
            NSLog(@"ios32: the guest's capture session would not stop: %@",
                  ios32::exceptionNameAndReasonForTheLog(e));
        }
    }
    nameWeakly(&camera_session_, nullptr);

    // CoreMotion, which delivers to a block and not to a delegate and so has
    // nothing to be cleared -- it has to be told to stop. All four sensors,
    // because a manager that was started for one may have been started for
    // another since, and -stop on a sensor that was never started is a no-op.
    for (void* m : motion_work_) {
        id mgr = (id)m;
        for (const char* stop : {"stopAccelerometerUpdates", "stopGyroUpdates",
                                 "stopMagnetometerUpdates",
                                 "stopDeviceMotionUpdates"}) {
            SEL s = sel_getUid(stop);
            if ([mgr respondsToSelector:s]) [mgr performSelector:s];
        }
        [mgr release];
    }
    if (!motion_work_.empty()) {
        NSLog(@"ios32: stopped %zu motion manager(s) the guest left running",
              motion_work_.size());
    }
    motion_work_.clear();

    // And the singletons it named itself the delegate of.
    for (const auto& pair : singleton_delegates_) {
        id obj = (id)pair.first;
        SEL setter = (SEL)pair.second;
        if ([obj respondsToSelector:setter]) {
            (void)((void (*)(id, SEL, id))objc_msgSend)(obj, setter, nil);
        }
        [obj release];
    }
    singleton_delegates_.clear();
    // And the file manager it was given instead of the process's own. Its
    // delegate is a guest object, so it must not outlive the session that made
    // it -- an NSFileManager holds its delegate weakly, but the manager itself
    // would otherwise be a live reference to nothing.
    if (guest_file_manager_) {
        [(NSFileManager*)guest_file_manager_ setDelegate:nil];
        [(id)guest_file_manager_ release];
        guest_file_manager_ = nullptr;
    }
    // Through the runtime, the slot being a weak reference: see
    // camera_delegate_.
    nameCameraDelegate(nullptr);
    nameWeakly(&camera_output_, nullptr);
    // And this side's own camera, whose timer is the one thing here that goes
    // on producing frames for a guest that has stopped.
    stopFakeCamera();
    // And its accelerometer, for the same reason.
    stopLevelAccelerometer();
    // The location managers a stopped guest had started. These are its
    // objects, so a grant answered after it ends must not reach them -- and
    // the next app's manager can be allocated at the same address. Released,
    // because the list holds a reference of its own; see askForLocationAccess.
    for (void* one : location_started_) [(id)one release];
    location_started_.clear();
    // And the frame the guest never came back for, which is one buffer the
    // capture pool does not get back until it is let go of.
    {
        std::lock_guard<std::mutex> held(camera_lock_);
        if (camera_pending_) CFRelease(camera_pending_);
        camera_pending_ = nullptr;
        if (camera_pending_connection_) CFRelease(camera_pending_connection_);
        camera_pending_connection_ = nullptr;
    }

    // Sound is the part of a stopped guest that keeps announcing itself.
    // OpenAL mixes on a thread of its own, so whatever the guest had queued
    // plays on regardless of the guest being gone; the context has to be taken
    // down rather than merely abandoned. Standing the session back down then
    // releases the hardware the audio bridge's output unit is holding. The
    // guest reactivates it for itself the next time it starts an output unit,
    // which is what makes this safe to do on the way out.
    //
    // Everything the guest made, and not only the context that happened to be
    // current: a guest that made none current on its way out -- one does, in
    // applicationWillResignActive: -- had nothing taken down at all, and the
    // buffers behind it held its decoded sound for the rest of the process. See
    // AlBridge::teardown.
    al_.teardown();
    // CoreAudio's own side of the same problem: an output unit runs on a
    // real-time thread that knows nothing about sessions, and goes on pulling
    // the render callback of a guest that has stopped answering.
    audio_.stop();
    // And the fourth way a guest of this age makes a noise, which was the one
    // nothing here had ever stopped. An AVAudioPlayer decodes inside
    // AVFoundation and holds an AudioQueue of its own, so a song the guest
    // started goes on playing after the session that started it has gone --
    // and the next launch starts a second one over the top of it. Through the
    // framework's IMP, as the windows below are, so that a guest subclass
    // cannot route the message back into code that has just stopped.
    for (void* p : guest_players_) {
        SEL quiet = [(id)p isKindOfClass:objc_getClass("AVAudioPlayer")]
                        ? @selector(stop) : @selector(pause);
        Class framework = [(id)p isKindOfClass:objc_getClass("AVAudioPlayer")]
                              ? objc_getClass("AVAudioPlayer")
                              : objc_getClass("AVPlayer");
        if (IMP imp = class_getMethodImplementation(framework, quiet))
            ((void (*)(id, SEL))imp)((id)p, quiet);
        [(id)p release];
    }
    guest_players_.clear();
    NSError* audio_err = nil;
    [[AVAudioSession sharedInstance]
          setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
              error:&audio_err];

    // Taking the guest's windows off the screen, through UIKit's own
    // implementation rather than the receiver's. A guest that subclassed
    // UIWindow gets an instance of a class this bridge synthesised, and an
    // ordinary `setHidden:` would resolve into guest code -- which is
    // precisely what has just stopped. Calling UIWindow's IMP asks for the
    // behaviour without the detour.
    //
    // Off the scene as well as out of sight, because the scene's window list is
    // the launcher's too and everything that walks it walks the guest's along
    // with its own. A hidden window is still listed, still answers, and still
    // holds the root view controller the guest gave it -- an object in a window
    // of memory the next launch empties. Turning the launcher to suit the next
    // app is enough to reach it: UIKit is asked which orientations each window
    // allows, and asking means retaining what it finds.
    IMP hide = class_getMethodImplementation([UIWindow class],
                                             @selector(setHidden:));
    IMP unscene = class_getMethodImplementation([UIWindow class],
                                                @selector(setWindowScene:));
    IMP unroot = class_getMethodImplementation([UIWindow class],
                                               @selector(setRootViewController:));
    // Each step in a handler of its own, because UIKit can refuse any of them
    // by raising, and a raise here has nothing above it but the launcher's
    // own animation completion: a window hidden into a scene whose binder says
    // it does not own it -- "Cannot attach bindable in a binder which doesn't
    // own it" -- is the end of the launcher. A window UIKit will not take down
    // is let go of all the same.
    auto quietly = [](const char* what, void (^step)(void)) {
        @try {
            step();
        } @catch (NSException* e) {
            NSLog(@"ios32: a guest window's %s at teardown raised %@; "
                  @"left as it is", what, ios32::exceptionNameAndReasonForTheLog(e));
        }
    };
    // The guest's first responder first, while its window is still up and its
    // objects are still whole. The keyboard's scene delegate keeps the
    // responder it is pinning input views for, and nothing else tells it the
    // responder has gone: with a text field still editing when the session
    // ends, the next launch's own chrome window, shown with -setHidden:NO, has
    // UIKit pin input views on behalf of that field -- taken apart by then --
    // and the launcher dies in objc_msgSend under -[UIKeyboardSceneDelegate
    // _beginPinningInputViewsOnBehalfOfResponder:].
    //
    // Through the host class's own methods, as the hiding below is, so no
    // guest override is asked; and the delegate is let go of first, because
    // UIKit asks it whether editing may end and the session that would have
    // said yes is over.
    //
    // A controller can be the responder as well as a view -- one that asks for
    // shakes makes itself first responder from -viewDidAppear: -- so each
    // view's controller is asked too. Every view of the window and every
    // view's controller is asked -isFirstResponder, which is the whole of
    // what a guest can make its window's first responder from a view or a
    // controller in it. The window is not asked for its responder: that is a
    // method no header has, and what it adds is only a responder that is
    // neither -- an object of the guest's own below UIResponder made first
    // responder by itself -- which is resigned by nothing here now.
    IMP subviews_of = class_getMethodImplementation([UIView class], @selector(subviews));
    IMP next_of = class_getMethodImplementation([UIView class], @selector(nextResponder));
    auto resign = [this](id r) {
        if (!r) return;
        Class host = object_getClass(r);
        while (host && isSynthesisedClass((const void*)host)) host = class_getSuperclass(host);
        if (!host) return;
        const BOOL first = ((BOOL (*)(id, SEL))class_getMethodImplementation(
            host, @selector(isFirstResponder)))(r, @selector(isFirstResponder));
        if (!first) return;
        if (class_respondsToSelector(host, @selector(setDelegate:)))
            ((void (*)(id, SEL, id))class_getMethodImplementation(
                host, @selector(setDelegate:)))(r, @selector(setDelegate:), nil);
        ((BOOL (*)(id, SEL))class_getMethodImplementation(
            host, @selector(resignFirstResponder)))(r, @selector(resignFirstResponder));
    };
    for (void* w : guest_windows_) {
        quietly("first responder", ^{
            std::vector<UIView*> work{(UIView*)w};
            while (!work.empty()) {
                UIView* v = work.back();
                work.pop_back();
                resign(v);
                // And every text input's delegate, editing or not: UIKit's
                // keyboard keeps the last input it served and asks it again,
                // and that input asks its delegate -- the guest's, about to be
                // taken apart. A field that was typed into and finished with
                // before the session ended is still that input.
                if (classDescendsFrom((const void*)object_getClass(v), [UITextField class]) ||
                    classDescendsFrom((const void*)object_getClass(v), [UITextView class]) ||
                    classDescendsFrom((const void*)object_getClass(v), [UISearchBar class])) {
                    Class host = object_getClass(v);
                    while (host && isSynthesisedClass((const void*)host))
                        host = class_getSuperclass(host);
                    if (host)
                        ((void (*)(id, SEL, id))class_getMethodImplementation(
                            host, @selector(setDelegate:)))(v, @selector(setDelegate:), nil);
                }
                id next = ((id (*)(id, SEL))next_of)(v, @selector(nextResponder));
                if (next && classDescendsFrom((const void*)object_getClass(next),
                                              [UIViewController class]))
                    resign(next);
                for (UIView* s in ((NSArray* (*)(id, SEL))subviews_of)(v, @selector(subviews)))
                    work.push_back(s);
            }
        });
    }
    // And every view of the guest's windows lets go of the guest controller it
    // names, before anything below moves one.
    //
    // A view tells its controller when it leaves its window -- -[UIViewController
    // viewDidMoveToWindow:shouldAppearOrDisappear:], through the view's
    // _viewDelegate -- and that method takes a weak reference to the
    // controller. Clearing a window's root moves every view in it, and
    // dismisses what the root presented besides: a sheet's content is taken
    // out of its UIDropShadowView as the dismissal ends. A guest controller
    // whose count has reached nothing by then is one libobjc will not hand a
    // weak reference to, and it ends the process for the asking.
    //
    // The count can reach nothing at any moment of this function, not only
    // before it. A controller is the target of a thread of its own, or of a
    // timer on one; the thread's send fails as the session ends, the thread
    // lets go of its target, and libobjc marks the object as deallocating on
    // that thread before the -dealloc it then sends has been refused. The
    // refusal cuts the view's pointer -- see detachControllerFromItsView --
    // but it is another thread's, and it had not come by the time this one
    // was moving the view: the launcher ended in weak_register_no_lock, under
    // -[UISheetPresentationController dismissalTransitionDidEnd:], with the
    // thread's failure just above it in the log and no refusal written.
    // So nothing is asked about the state of any one controller, which would
    // be an answer that can change before it is used; every view is cut, and
    // what UIKit then moves has no guest controller to tell.
    //
    // Nothing is lost by it. What the view would have had its controller told
    // is that it is disappearing, which is guest code and is refused from the
    // top of this function on; and the teardown cuts the same pointer for
    // every guest controller it takes apart. Only a controller of a class this
    // session synthesised: UIKit's own are cleared by -[UIViewController
    // dealloc], which a guest instance's teardown never runs. Read as an ivar
    // and asked of nothing, so no guest override is run and no dying object is
    // sent a message. The ivar is not in the SDK, and what is published to
    // let a view go of its controller sends the controller a message: see
    // detachControllerFromItsChildren.
    static Ivar view_delegate = class_getInstanceVariable([UIView class], "_viewDelegate");
    auto forgetGuestControllers = [this, subviews_of](UIView* top) -> uint32_t {
        uint32_t cut = 0;
        if (!view_delegate || !top) return cut;
        std::vector<UIView*> work{top};
        while (!work.empty()) {
            UIView* v = work.back();
            work.pop_back();
            id named = object_getIvar(v, view_delegate);
            if (named && isNativeObject((const void*)named) &&
                isSynthesisedClass((const void*)object_getClass(named))) {
                object_setIvar(v, view_delegate, nil);
                ++cut;
            }
            for (UIView* s in ((NSArray* (*)(id, SEL))subviews_of)(v, @selector(subviews)))
                work.push_back(s);
        }
        return cut;
    };
    __block uint32_t controllers_cut = 0;
    for (void* w : guest_windows_) {
        quietly("controllers", ^{ controllers_cut += forgetGuestControllers((UIView*)w); });
    }
    if (controllers_cut) {
        NSLog(@"ios32: %u of the guest's controllers were still named by a view in "
              @"its windows at the stop; the views let go of them before they move",
              controllers_cut);
    }
    for (void* w : guest_windows_) {
        quietly("hiding", ^{ ((void (*)(id, SEL, BOOL))hide)((id)w, @selector(setHidden:), YES); });
        quietly("root", ^{ ((void (*)(id, SEL, id))unroot)((id)w, @selector(setRootViewController:), nil); });
        quietly("scene", ^{ ((void (*)(id, SEL, id))unscene)((id)w, @selector(setWindowScene:), nil); });
        [(id)w release];
    }
    guest_windows_.clear();
    emptied_windows_.clear();
    let_go_windows_.clear();
    let_go_told_.clear();
    for (const auto& r : roots_let_go_) nameWeakly(&r->weak, nullptr);
    roots_let_go_.clear();
    roots_kept_.clear();
    key_window_ = nullptr;
    key_before_system_window_ = nullptr;

    // And any window of the guest's that never reached that list.
    //
    // guest_windows_ holds what came through adoptWindow, and a guest can make
    // a window without going near it. One that does is left on the scene when
    // the session ends: it stays *key* with its GL view still in it, so the
    // next app's touches go to a window belonging to an app that is no longer
    // running, and the next app looks dead on arrival. The window report writes
    // it down, which is how it was found.
    //
    // Recognised by what is inside it rather than by how it was made: a
    // window holding a view of a class this session synthesised is the
    // guest's, whoever created it. The launcher's own windows hold SwiftUI
    // hosting controllers and cannot match, and a system window
    // (UIInputWindowController and its like) holds UIKit's own views.
    if (!synthesised_classes_.empty()) {
        __block bool (^ours)(UIView*) = nil;
        ours = ^bool(UIView* v) {
            if (synthesised_classes_.count((const void*)object_getClass(v)))
                return true;
            for (UIView* sub in v.subviews)
                if (ours(sub)) return true;
            return false;
        };
        for (UIScene* sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow* w in [((UIWindowScene*)sc).windows copy]) {
                if (!ours(w)) continue;
                // As above, before its views are moved.
                quietly("controllers", ^{ forgetGuestControllers(w); });
                quietly("hiding", ^{ ((void (*)(id, SEL, BOOL))hide)(w, @selector(setHidden:), YES); });
                quietly("root", ^{
                    ((void (*)(id, SEL, id))unroot)(w, @selector(setRootViewController:), nil);
                });
                quietly("scene", ^{
                    ((void (*)(id, SEL, id))unscene)(w, @selector(setWindowScene:), nil);
                });
                NSLog(@"ios32: a window the guest made outside adoptWindow was "
                      @"still on the screen at teardown; taken down");
            }
        }
    }

    // And every view of the guest's that is in a hierarchy which is not one of
    // those windows.
    //
    // A guest adds its screen to whatever window it can find, and under scenes
    // the one it finds is the launcher's -- see keyWindow, which answers nil
    // for the guest's own. Those views are nowhere in guest_windows_ and
    // nothing else takes them out, so UIKit goes on laying them out for the
    // rest of the process: after a guest stopped, every layout pass sent
    // -[UITabBar sizeThatFits:] to a guest that had gone, for ever, and each
    // one had to be refused.
    //
    // Only the guest's own classes are taken, because those are the only views
    // this side made -- a launcher view is not ours to remove -- and through
    // UIView's own removeFromSuperview rather than the receiver's, for the
    // same reason the windows above are hidden through UIWindow's: the
    // override would be guest code, and guest code is what has stopped.
    {
        IMP unparent = class_getMethodImplementation(
            [UIView class], @selector(removeFromSuperview));
        uint32_t taken = 0;
        // Depth-first, and over a copy of each subview list, because removing
        // a view mutates the list being walked.
        std::function<void(UIView*)> sweep = [&](UIView* v) {
            for (UIView* sub in [[v.subviews copy] autorelease]) {
                if (synthesised_classes_.count((const void*)object_getClass(sub))) {
                    // A move like the windows' own, so the same cut first.
                    forgetGuestControllers(sub);
                    ((void (*)(id, SEL))unparent)(sub, @selector(removeFromSuperview));
                    ++taken;
                    continue;
                }
                sweep(sub);
            }
        };
        for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow* w in ((UIWindowScene*)scene).windows) sweep(w);
        }
        if (taken) {
            NSLog(@"ios32: %u of the guest's views were still in a window that "
                  @"is not its own; taken out",
                  taken);
        }
    }
#endif

    // The files, last, because everything above can still be reading one --
    // the audio bridge pulls its render callback and a movie decodes off a
    // stream -- and because a descriptor is the one thing here whose cost is
    // paid by the session *after* next. Nothing else closes them: the handles
    // go with the guest's memory and the host side of each was left open.
    // Measured during a fourth launch, the first session's film, its
    // database, its sound bank and its Unity asset files were all still held;
    // see LibcBridge::closeOpenFiles.
    //
    // The sockets made for the guest with no callbacks and never invalidated
    // by it are invalidated first: CoreFoundation keeps a valid socket by its
    // descriptor's number and would answer the next session's with this one.
    // They were told not to close; closeOpenFiles does.
    for (const auto& entry : plain_sockets_) {
        CFSocketInvalidate((CFSocketRef)entry.first);
        CFRelease((CFSocketRef)entry.first);
    }
    plain_sockets_.clear();
    libc_.closeOpenFiles();
    // The guest's observation-info tags are the session's; see the arm in
    // msgSendBody. Last, when no thread of the guest's can add another.
    {
        std::lock_guard<std::mutex> held(observation_info_mutex_);
        guest_observation_info_.clear();
    }
}
