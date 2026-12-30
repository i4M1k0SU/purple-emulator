// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::bindDataSymbols(), and the C++ runtime's symbols.
constexpr CxxRuntimeType kCxxTypes[] = {
    {"__ZTIc", "c", nullptr},   {"__ZTIi", "i", nullptr},
    {"__ZTIb", "b", nullptr},   {"__ZTIw", "w", nullptr},
    // The rest of the fundamental types, each a vptr and its one-letter name.
    {"__ZTIa", "a", nullptr},   {"__ZTIh", "h", nullptr},
    {"__ZTIs", "s", nullptr},   {"__ZTIt", "t", nullptr},
    {"__ZTIj", "j", nullptr},   {"__ZTIl", "l", nullptr},
    {"__ZTIm", "m", nullptr},   {"__ZTIx", "x", nullptr},
    {"__ZTIy", "y", nullptr},   {"__ZTIf", "f", nullptr},
    {"__ZTId", "d", nullptr},   {"__ZTIe", "e", nullptr},
    {"__ZTIv", "v", nullptr},
    {"__ZTIPKc", "PKc", "__ZTIc"}, {"__ZTIPKi", "PKi", "__ZTIi"},
    {"__ZTIPKw", "PKw", "__ZTIw"},
    {"__ZTIPc", "Pc", "__ZTIc"},   {"__ZTIPv", "Pv", "__ZTIv"},
    {"__ZTIPKv", "PKv", "__ZTIv"},
    {"__ZTIPKh", "PKh", "__ZTIh"},
    // A pointer to each of the other fundamental types, plain and const. Two
    // apps import thirty of these between them: a catch clause's records,
    // emitted whether or not anything is thrown.
    {"__ZTIPa", "Pa", "__ZTIa"},   {"__ZTIPKa", "PKa", "__ZTIa"},
    {"__ZTIPb", "Pb", "__ZTIb"},   {"__ZTIPKb", "PKb", "__ZTIb"},
    {"__ZTIPd", "Pd", "__ZTId"},   {"__ZTIPKd", "PKd", "__ZTId"},
    {"__ZTIPe", "Pe", "__ZTIe"},   {"__ZTIPKe", "PKe", "__ZTIe"},
    {"__ZTIPf", "Pf", "__ZTIf"},   {"__ZTIPKf", "PKf", "__ZTIf"},
    {"__ZTIPh", "Ph", "__ZTIh"},
    {"__ZTIPi", "Pi", "__ZTIi"},
    {"__ZTIPj", "Pj", "__ZTIj"},   {"__ZTIPKj", "PKj", "__ZTIj"},
    {"__ZTIPl", "Pl", "__ZTIl"},   {"__ZTIPKl", "PKl", "__ZTIl"},
    {"__ZTIPm", "Pm", "__ZTIm"},   {"__ZTIPKm", "PKm", "__ZTIm"},
    {"__ZTIPs", "Ps", "__ZTIs"},   {"__ZTIPKs", "PKs", "__ZTIs"},
    {"__ZTIPt", "Pt", "__ZTIt"},   {"__ZTIPKt", "PKt", "__ZTIt"},
    {"__ZTIPw", "Pw", "__ZTIw"},
    {"__ZTIPx", "Px", "__ZTIx"},   {"__ZTIPKx", "PKx", "__ZTIx"},
    {"__ZTIPy", "Py", "__ZTIy"},   {"__ZTIPKy", "PKy", "__ZTIy"},
};
// Whether this side owns a name, asked without building anything. The bind
// loop needs it before the records exist, to keep the inspection fallback from
// answering one of these out of the *host's* own libc++abi -- which has a
// _ZTISt9exception of its own, at an address the guest cannot use.
bool cxxRuntimeOwns(const std::string& symbol) {
    for (const auto& c : kCxxClasses)
        if (symbol == c.type_info || symbol == c.vtable) return true;
    for (const auto& t : kCxxTypes)
        if (symbol == t.type_info) return true;
    // And the iostreams tables, which are built the same way out of the same
    // kind of parts but belong to LibcBridge, because that is where every
    // function those slots hold is answered.
    return LibcBridge::ownsIostreamTable(symbol);
}
}  // namespace

uint32_t ObjCBridge::cxxRuntimeSymbol(const std::string& name) {
    if (!cxx_runtime_built_) {
        cxx_runtime_built_ = true;
        // The vptr each kind of type_info carries, taken from what this side
        // bound the __cxxabiv1 vtables to. Identity is the whole of what a
        // type_info comparison is, so a record whose vptr is not the one the
        // guest's own records hold is a record findSubobject cannot classify
        // -- and a cast or a catch that reaches it answers "cannot decide"
        // rather than answering wrongly.
        //
        // A kind the guest bound no vtable for gets a stand-in of this side's.
        // That is the ordinary case for the pointer and fundamental kinds, not
        // a guest with machinery of its own: a program imports
        // __pointer_type_info's vtable only when it has a pointer type_info of
        // its own, and one that throws a `char*` to catch it as a `void*`
        // imports both records from libstdc++ and has none. With a zero vptr
        // there, the personality routine could not say the thrown type was a
        // pointer at all, and refused a catch every runtime takes. The
        // stand-in is a vtable's worth of zeros nothing calls through --
        // type_info's virtuals are the runtime's own, and the runtime is this
        // side -- whose address is the kind, told to the catch matcher apart
        // from the guest's vtables (LibcBridge::rtti_own_vptr_).
        auto kindVptr = [&](int kind, const char* vtable) -> uint32_t {
            if (const uint32_t bound = boundDataSymbol(vtable))
                return bound + kCxxVptrOffset;
            // Eleven words: the two every vtable begins with and the nine
            // virtuals the widest of the kinds has.
            constexpr uint32_t kStandInSize = 44;
            const uint32_t vt = allocGuest(kStandInSize);
            if (!vt) return 0;
            memset(memory_.host(vt), 0, kStandInSize);
            libc_.setOwnRttiVptr(kind, vt + kCxxVptrOffset);
            return vt + kCxxVptrOffset;
        };
        const uint32_t class_vptr =
            kindVptr(0, "__ZTVN10__cxxabiv117__class_type_infoE");
        const uint32_t si_vptr =
            kindVptr(1, "__ZTVN10__cxxabiv120__si_class_type_infoE");
        const uint32_t pointer_vptr =
            kindVptr(3, "__ZTVN10__cxxabiv119__pointer_type_infoE");
        const uint32_t fundamental_vptr =
            kindVptr(5, "__ZTVN10__cxxabiv123__fundamental_type_infoE");
        auto text = [&](const char* s) -> uint32_t {
            const uint32_t n = static_cast<uint32_t>(strlen(s)) + 1;
            const uint32_t at = allocGuest(n);
            if (at) memcpy(memory_.host(at), s, n);
            return at;
        };
        // Addresses for the whole graph first and contents second, because a
        // base and a pointee are other records in it.
        for (const auto& t : kCxxTypes) cxx_runtime_[t.type_info] = allocGuest(16);
        for (const auto& c : kCxxClasses) {
            cxx_runtime_[c.type_info] = allocGuest(12);
            cxx_runtime_[c.vtable] = allocGuest(kCxxVtableSize);
        }
        for (const auto& t : kCxxTypes) {
            const uint32_t at = cxx_runtime_[t.type_info];
            if (!at) continue;
            memset(memory_.host(at), 0, 16);
            const uint32_t vptr = t.pointee ? pointer_vptr : fundamental_vptr;
            memory_.write<uint32_t>(at, vptr);
            memory_.write<uint32_t>(at + 4, text(t.name));
            if (t.pointee) {
                // __flags: __const_mask for the K in PKc, and nothing for
                // the plain pointer Pc, which a catch of `const char*` may
                // take but a catch of `char*` thrown as const may not.
                memory_.write<uint32_t>(at + 8, t.name[1] == 'K' ? 1u : 0u);
                memory_.write<uint32_t>(at + 12, cxx_runtime_[t.pointee]);
            }
        }
        for (const auto& c : kCxxClasses) {
            const uint32_t at = cxx_runtime_[c.type_info];
            if (at) {
                memset(memory_.host(at), 0, 12);
                const uint32_t vptr = c.base ? si_vptr : class_vptr;
                memory_.write<uint32_t>(at, vptr);
                memory_.write<uint32_t>(at + 4, text(c.name));
                // Single inheritance, public, at offset zero, which is the
                // whole of what __si_class_type_info means -- and what each of
                // these classes really is.
                if (c.base) memory_.write<uint32_t>(at + 8, cxx_runtime_[c.base]);
            }
            const uint32_t vt = cxx_runtime_[c.vtable];
            if (!vt) continue;
            memset(memory_.host(vt), 0, kCxxVtableSize);
            memory_.write<uint32_t>(vt + 4, at);
            // Traps, not zeros. A catch of one of these calls what() through
            // the vptr and a delete calls the second destructor through it, so
            // unlike the __cxxabiv1 vtables next door these slots are branched
            // to -- and a trap is the one address in the guest's world that
            // means "ask this side", which is what an import already is.
            memory_.write<uint32_t>(vt + 8, loader_.trapForSymbol(c.dtor));
            memory_.write<uint32_t>(vt + 12, loader_.trapForSymbol(c.deleting_dtor));
            memory_.write<uint32_t>(vt + 16, loader_.trapForSymbol(c.what));
        }
    }
    auto it = cxx_runtime_.find(name);
    return it == cxx_runtime_.end() ? 0 : it->second;
}

// Every framework constant whose variable is known to hold an object.
// Lifted to file scope so that dlsym can consult the same list: the
// Facebook SDK resolves these by name at run time and the app need not
// import them at all, so a bind site is not always there to hand back.
// See namedObjectCell.
namespace {
static const char* const kNamedObjects[] = {
    "kSecClass",         "kSecClassGenericPassword", "kSecAttrAccount",
    "kSecAttrService",   "kSecMatchLimit",           "kSecMatchLimitOne",
    "kSecMatchItemList", "kSecReturnAttributes",     "kSecReturnData",
    "kSecReturnPersistentRef", "kSecReturnRef",      "kSecValueData",
    // The other thing the keychain stores. A wrapper around an RSA key
    // builds its query out of these the same way a password wrapper builds
    // one out of the names above, and stops on the first that is nil.
    // How the item is protected, which a keychain wrapper sets on every
    // write. The Facebook SDK resolves both by name and imports neither.
    "kSecAttrAccessible", "kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly",
    "kSecClassKey",      "kSecAttrApplicationTag",   "kSecAttrKeyClass",
    "kSecAttrKeyClassPublic", "kSecAttrKeyType",     "kSecAttrKeyTypeRSA",
    "kSecAttrCanDecrypt",
    "kCFBooleanTrue", "kCFBooleanFalse",
    // What a capture session is assembled from. AVFoundation takes its
    // media types, its session presets and its pixel format as constants
    // and reads nothing else in their place, so unbound these are not a
    // vaguer request but an unanswerable one: a nil media type names no
    // medium to enumerate, a nil preset raises where it is set, and a nil
    // key ends the dictionary a video output's settings are built as. An
    // AR guest puts all three within a few statements of each other and
    // the enumeration comes first, so a phone with three cameras reported
    // none -- and reported it quietly, because nothing had been asked.
    "AVMediaTypeVideo", "AVMediaTypeAudio",
    "AVCaptureSessionPresetLow", "AVCaptureSessionPresetMedium",
    "AVCaptureSessionPresetHigh", "AVCaptureSessionPresetPhoto",
    "AVCaptureSessionPreset352x288", "AVCaptureSessionPreset640x480",
    "AVCaptureSessionPreset1280x720", "AVCaptureSessionPreset1920x1080",
    "AVLayerVideoGravityResize", "AVLayerVideoGravityResizeAspect",
    "AVLayerVideoGravityResizeAspectFill",
    "kCVPixelBufferPixelFormatTypeKey", "kCVPixelBufferWidthKey",
    "kCVPixelBufferHeightKey",
    // What a guest asks NSLocale with. Unbound these are not a question
    // with no answer but no question at all -- -[NSLocale objectForKey:]
    // answers nil for a nil key -- and the answer goes somewhere that
    // minds: the Papaya SDK puts the currency code straight into the
    // dictionary it logs in with, so "object cannot be nil (key:
    // currency)" ended a guest's launch one statement later.
    "NSLocaleIdentifier", "NSLocaleLanguageCode", "NSLocaleCountryCode",
    "NSLocaleCurrencyCode", "NSLocaleCurrencySymbol",
    // How a layer animation is spelled. Core Animation takes each of these
    // by name and refuses anything it does not recognise, so nil is not a
    // default curve but a raise: +[CAMediaTimingFunction functionWithName:]
    // threw "unknown timing function name: (null)" out of a guest's
    // score banner, which ended the callback that was building it and left
    // the screen the colour the transition had faded it to.
    "kCAMediaTimingFunctionLinear", "kCAMediaTimingFunctionEaseIn",
    "kCAMediaTimingFunctionEaseOut", "kCAMediaTimingFunctionEaseInEaseOut",
    "kCAMediaTimingFunctionDefault", "kCATransition", "kCATransitionFade",
    "kCATransitionMoveIn", "kCATransitionPush", "kCATransitionReveal",
    "kCATransitionFromRight", "kCATransitionFromLeft", "kCATransitionFromTop",
    "kCATransitionFromBottom",
    // What a Core Data context is told to do about a conflict. These read
    // like constants and are not: the five policy objects are built and
    // stored by +[NSMergePolicy initialize], so the variable holds the nil
    // it was loaded with until something touches that class -- measured on
    // the simulator, where NSOverwriteMergePolicy is nil after dlopening
    // CoreData and an NSMergePolicy the moment +[NSMergePolicy class] is
    // asked for. That is why byInspection cannot find them: it reads the
    // variable, and at bind time the variable is empty.
    //
    // The two staged apps that import NSOverwriteMergePolicy both import
    // NSManagedObjectContext beside it, so bindClasses has already brought
    // CoreData in by the time this runs. What the constant is for is
    // -setMergePolicy:, which takes the nil as a policy of its own and then
    // raises on the first save with a conflict in it. The other four are here
    // because which one an app picks is its own choice and one +initialize
    // fills all five.
    "NSErrorMergePolicy", "NSMergeByPropertyStoreTrumpMergePolicy",
    "NSMergeByPropertyObjectTrumpMergePolicy", "NSOverwriteMergePolicy",
    "NSRollbackMergePolicy",
};
}  // namespace

// A cell holding a framework constant the guest never imported, for dlsym.
//
// boundDataSymbolAddress hands back what dyld filled a slot in with, which
// works only for a symbol the guest's own import table names. The Facebook SDK's
// FBSDKDynamicFrameworkLoader does not import what it resolves -- that is the
// point of it -- and it dereferences what dlsym answers without checking:
//
//     static CFTypeRef* p = dlsym(handle, "kSecAttrService");
//     return *p;
//
// A guest can import some of the kSec* names and ask for more than it imports.
// When kSecAttrService is one it asks for and does not import, the load answers
// nothing and the SDK faults at address zero, inside
// -application:didFinishLaunchingWithOptions:.
//
// So a cell is made: four bytes of guest memory holding a handle to the
// object, which is the same thing bindDataSymbols writes into a real bind
// site. One per name for the life of the session, because the SDK caches the
// pointer in a static and a second cell would be a second identity for a
// constant that is compared by identity.
//
// Only names the bridge already knows to hold an object. Nothing about a
// symbol's name says whether its variable holds an object, a struct or a
// double -- kCFTypeDictionaryValueCallBacks sits right beside these and is a
// struct -- so the list is the one bindDataSymbols uses and not a guess.
// A framework class asked for by its symbol. The address of
// OBJC_CLASS_$_Foo is the class itself, so the answer is the word
// objc_getClass gives a guest for "Foo", through the same stand-ins.
//
// The Facebook SDK's dynamic loader asks this way: it dlopens
// Accounts.framework by path and resolves ACAccountStore with
// dlsym(handle, "OBJC_CLASS_$_ACAccountStore"). The host's own dlsym found the
// symbol, so the framework branch handed back a function's trap, and the
// guest's +alloc went to it -- "receiver is the unresolved class". The
// metaclass's symbol answers with the metaclass.
uint32_t ObjCBridge::classSymbolWord(const std::string& name) {
    static const std::string kClass = "OBJC_CLASS_$_";
    static const std::string kMeta = "OBJC_METACLASS_$_";
    const bool meta = name.compare(0, kMeta.size(), kMeta) == 0;
    if (!meta && name.compare(0, kClass.size(), kClass) != 0) return 0;
    const char* want = name.c_str() + (meta ? kMeta.size() : kClass.size());
    if (!*want) return 0;
    Class cls = objc_getClass(substitutedClassName(want, metalGlActive()));
    if (!cls) return 0;
    return handleFor(meta ? (void*)object_getClass(cls) : (void*)cls);
}

// The empty representation std::string's _S_empty_rep() returns.
//
// libstdc++ keeps one static, zeroed _Rep that every empty string points at,
// and its inlined code tells a shared empty string from one with a block of
// its own by comparing against that address. A guest that reads the storage
// directly imports __ZNSs4_Rep20_S_empty_rep_storageE and bindDataSymbols gave
// it sixteen bytes. A guest built so that it asks the function instead imports
// only _S_empty_rep(), and then there was no storage to answer with and the
// call failed -- in a view controller's -viewDidLoad, the first time it built
// an empty string. Its own sixteen zeroed bytes are the same thing: what the
// guest needs is one address that never changes for the session, and a
// header that reads as no length, no capacity and one owner. Made with
// allocGuest, which the string heap's free does not own, so a string that
// leaves the shared representation for a block of its own cannot free it.
uint32_t ObjCBridge::emptyStringRep() {
    if (uint32_t bound = boundDataSymbol("__ZNSs4_Rep20_S_empty_rep_storageE")) return bound;
    if (uint32_t made = empty_rep_cell_.load()) return made;
    const uint32_t cell = allocGuest(16);
    if (!cell) return 0;
    for (uint32_t i = 0; i < 16; i += 4) memory_.write<uint32_t>(cell + i, 0);
    uint32_t expected = 0;
    // Two threads asking first both made a cell; the one stored wins and the
    // other is sixteen bytes nobody points at.
    if (!empty_rep_cell_.compare_exchange_strong(expected, cell)) return expected;
    NSLog(@"ios32: the guest asked std::string::_S_empty_rep() without importing "
          @"its storage; answered at %#x", cell);
    return cell;
}

uint32_t ObjCBridge::namedObjectCell(const char* name, bool any_object) {
    if (!name || !*name) return 0;
    auto cached = named_cells_.find(name);
    if (cached != named_cells_.end()) return cached->second;
    // The tokens in this family that are not objects. Bound as a zero word
    // where the guest imports them -- see bindDataSymbols, and the header that
    // says an unrecognised source means the default is used -- so a cell
    // holding zero is the same answer by the other route. IOKit's master port
    // is the null port on iOS, and a guest that resolves it with
    // dlsym(RTLD_DEFAULT, "kIOMasterPortDefault") beside the functions it reads
    // the battery through then reads the word without a check.
    const bool zero_word = strcmp(name, "kSecRandomDefault") == 0 ||
                           strcmp(name, "kIOMasterPortDefault") == 0 ||
                           strcmp(name, "kIOMainPortDefault") == 0;
    bool known = zero_word;
    for (const char* s : kNamedObjects) {
        if (strcmp(s, name) == 0) { known = true; break; }
    }
    id obj = nil;
    if (!zero_word) {
        // A name off the list is asked of the variable itself, as
        // bindDataSymbols' byInspection asks it of an import: nativeClassOf
        // reads the isa without messaging, so a variable that holds a struct,
        // a double or code -- a function's name answers with its first
        // instruction -- is refused by reading it. Functions therefore still
        // fail, which Mono's p/invoke fallback depends on.
        //
        // Chartboost is the case. Its CBDynamicallyLoadedDependencies resolves
        // NSSQLiteStoreType out of CoreData by name, and in a guest that
        // imports nothing of CoreData's the store type was nil, the store was
        // never opened, and every request Chartboost queued raised in
        // -[NSManagedObjectContext save:].
        //
        // Only for a framework's handle. Asked of RTLD_DEFAULT, a name may be
        // one of the guest's own exports, which dlsym searches after this and
        // which has to win.
        if (!known && (!any_object || strncmp(name, "OBJC_", 5) == 0)) return 0;
        void** slot = static_cast<void**>(dlsym(RTLD_DEFAULT, name));
        obj = slot ? (id)*slot : nil;
        if (!obj) return 0;
        if (!known && !nativeClassOf((void*)obj)) return 0;
    }
    const uint32_t cell = allocGuest(4);
    if (!cell) return 0;
    memory_.write<uint32_t>(cell, obj ? handleFor((void*)obj) : 0);
    named_cells_.emplace(name, cell);
    NSLog(@"ios32: the guest asked dlsym for %s, which it does not import; "
          @"answered at %#x", name, cell);
    return cell;
}

// Every source type <dispatch/source.h> declares, by the variable whose
// address it is and spelled the way the header spells it. See bindDataSymbols
// for why all of them are bound and not only the ones answered.
static const struct {
    const char* symbol;
    const char* spelling;
} kSourceTypes[] = {
    {"__dispatch_source_type_timer", "DISPATCH_SOURCE_TYPE_TIMER"},
    {"__dispatch_source_type_proc", "DISPATCH_SOURCE_TYPE_PROC"},
    {"__dispatch_source_type_vnode", "DISPATCH_SOURCE_TYPE_VNODE"},
    {"__dispatch_source_type_data_add", "DISPATCH_SOURCE_TYPE_DATA_ADD"},
    {"__dispatch_source_type_data_or", "DISPATCH_SOURCE_TYPE_DATA_OR"},
    {"__dispatch_source_type_data_replace",
     "DISPATCH_SOURCE_TYPE_DATA_REPLACE"},
    {"__dispatch_source_type_mach_recv", "DISPATCH_SOURCE_TYPE_MACH_RECV"},
    {"__dispatch_source_type_mach_send", "DISPATCH_SOURCE_TYPE_MACH_SEND"},
    {"__dispatch_source_type_memorypressure",
     "DISPATCH_SOURCE_TYPE_MEMORYPRESSURE"},
    {"__dispatch_source_type_read", "DISPATCH_SOURCE_TYPE_READ"},
    {"__dispatch_source_type_signal", "DISPATCH_SOURCE_TYPE_SIGNAL"},
    {"__dispatch_source_type_write", "DISPATCH_SOURCE_TYPE_WRITE"},
};

// What a libdispatch variable's address means here, once it has one.
//
// A source type's address is where it gets the identity dispatch_source_create
// compares against -- kept by address rather than in a field apiece, so that a
// refusal can say which type it was handed however many of them the guest
// imported. DISPATCH_DATA_EMPTY is its variable's address too, and a data
// object of nothing. DISPATCH_DATA_DESTRUCTOR_FREE and _MUNMAP are the values
// the guest loads out of theirs, so each holds its own address and
// dispatch_data_create tells them apart by it.
void ObjCBridge::noteDispatchVariable(const std::string& symbol, uint32_t addr) {
    // The main queue is the address of _dispatch_main_q; said here, where a
    // harness whose app never imported it can say it too.
    if (symbol == "__dispatch_main_q") main_queue_ = addr;
    for (const auto& t : kSourceTypes) {
        if (symbol != t.symbol) continue;
        source_types_[addr] = t.spelling;
        if (symbol == "__dispatch_source_type_timer") source_type_timer_ = addr;
    }
    if (symbol == "__dispatch_data_empty") {
        data_empty_ = addr;
        dispatch_data_[addr] = {};
    }
    if (symbol == "__dispatch_data_destructor_free" ||
        symbol == "__dispatch_data_destructor_munmap") {
        memory_.write<uint32_t>(addr, addr);
        (symbol == "__dispatch_data_destructor_free" ? data_destructor_free_
                                                     : data_destructor_munmap_) = addr;
    }
}

// basic_string's npos, at both character widths and in both libraries, as
// armv7's libstdc++.6.dylib and libc++.1.dylib define it: size_type's -1.
//
// A guest that only compares against npos never imports it -- the in-class
// initialiser is folded into the comparison -- but one that binds it to a
// reference does: std::make_pair(npos, 0), a std::min against it. Left
// unbound the slot keeps its import trap, and the trap page reads as zero, so
// that guest's npos is 0 while the comparisons around it still say -1. A
// tokenizer that answers {npos, 0} at the end of its string then says "a
// piece at position 0" for ever.
//
// IOS32_STRING_NPOS=0 leaves the four as traps, as they were.
bool ObjCBridge::basicStringConstant(const std::string& symbol, uint32_t* value) {
    static const bool on = [] {
        const char* v = getenv("IOS32_STRING_NPOS");
        return !(v && v[0] == '0' && !v[1]);
    }();
    if (!on) return false;
    static const std::pair<const char*, uint32_t> kConstants[] = {
        {"__ZNSs4nposE", 0xFFFFFFFFu},
        {"__ZNSbIwSt11char_traitsIwESaIwEE4nposE", 0xFFFFFFFFu},
        {"__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE4nposE", 0xFFFFFFFFu},
        {"__ZNSt3__112basic_stringIwNS_11char_traitsIwEENS_9allocatorIwEEE4nposE", 0xFFFFFFFFu},
    };
    for (const auto& [name, v] : kConstants) {
        if (symbol != name) continue;
        *value = v;
        return true;
    }
    return false;
}

// CoreFoundation's allocator constants, each a variable holding a
// CFAllocatorRef, and the word a guest reads out of it.
//
// kCFAllocatorDefault is null on a device and null here: "the default
// allocator", which every creation function is handed. The others are not
// null there, and a guest tells them from the default by nothing else.
// kCFAllocatorNull is the one that matters: as a deallocator it says "these
// bytes are not yours to free", and as an allocator it allocates nothing.
// Bound to a zeroed word, as it was, the guest that named it had named the
// default instead -- a constructor over bytes it kept was handed the
// allocator whose deallocation is free(), and a block buffer asked to use
// the guest's memory where it lay copied it, because the comparison against
// kCFAllocatorNull on this side could never be true.
//
// So each that is an object is a handle for the host's own, which a bridge
// turns back into that object the way it turns any token back: the generated
// ones through tokenFor, a hand-written one through objectFor or
// isNullAllocator. kCFAllocatorUseContext is not an object on either side --
// it is the number 0x3ab, meaningful only to CFAllocatorCreate -- and is that
// number here.
//
// IOS32_ALLOCATOR_CONSTANTS=0 binds the default, the system default and the
// null one to a zeroed word each and leaves the others to the general rules,
// as before.
bool ObjCBridge::allocatorConstant(const std::string& symbol, uint32_t* word) {
    static const bool on = [] {
        const char* v = getenv("IOS32_ALLOCATOR_CONSTANTS");
        return !(v && v[0] == '0' && !v[1]);
    }();
    *word = 0;
    if (symbol == "_kCFAllocatorDefault") return true;
    // Spelled whole, each of them: tools/census.py reads the names answered
    // here off this file.
    static const struct {
        const char* symbol;
        bool was_zeroed;
        const CFAllocatorRef* host;
    } kOthers[] = {
        {"_kCFAllocatorNull", true, &kCFAllocatorNull},
        {"_kCFAllocatorSystemDefault", true, &kCFAllocatorSystemDefault},
        {"_kCFAllocatorMalloc", false, &kCFAllocatorMalloc},
        {"_kCFAllocatorMallocZone", false, &kCFAllocatorMallocZone},
        {"_kCFAllocatorUseContext", false, nullptr},
    };
    for (const auto& other : kOthers) {
        if (symbol != other.symbol) continue;
        if (!on) return other.was_zeroed;
        *word = other.host ? handleFor((void*)*other.host) : 0x3ab;
        return true;
    }
    return false;
}

bool ObjCBridge::isNullAllocator(uint32_t word) const {
    return word && isHandle(word) && objectFor(word) == (void*)kCFAllocatorNull;
}

// The hand-written bridges that make a CoreFoundation object, by name.
//
// On a device a creation handed kCFAllocatorNull gets no memory and answers
// NULL. The generated bridges know which argument is the allocator from the
// SDK's declaration and answer that themselves -- see gen::invoke. A
// hand-written one reads its arguments by hand, and nearly all of them step
// over the allocator: there was only ever one a guest could name. So the
// question is asked once, in front of all of them, by the convention
// CoreFoundation, CFNetwork and SystemConfiguration keep without exception:
// a function with Create in its name takes its allocator first.
//
// Not the stream pairs, which answer through two out-parameters and are
// left to their own bridges; and not CoreMedia's or CoreVideo's, which
// answer a status of their own and are handed the allocator to find it.
bool ObjCBridge::makesWithAllocator(const char* symbol) {
    if (!symbol) return false;
    if (strncmp(symbol, "_CF", 3) != 0 && strncmp(symbol, "_SC", 3) != 0) return false;
    if (!strstr(symbol, "Create")) return false;
    if (!strncmp(symbol + 3, "StreamCreatePair", 16)) return false;
    return gen::lookup(symbol) == nullptr;
}

void ObjCBridge::noteEmptyPolicies() {
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 3) {
        NSLog(@"ios32: SecTrustCreateWithCertificates was given an empty array of policies; "
              @"given on as none, which is what the era's Security made of it");
    }
}

void ObjCBridge::noteNullAllocator(const char* symbol) {
    static std::mutex lock;
    static std::set<std::string> said;
    std::lock_guard<std::mutex> g(lock);
    if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    NSLog(@"ios32: %s was asked to make its answer with kCFAllocatorNull, which "
          @"allocates nothing; it is answered with nothing, as a device answers "
          @"it, and the call is not made",
          symbol ? symbol : "?");
}

std::string ObjCBridge::cxxVariableName(const std::string& symbol) {
    if (symbol.compare(0, 3, "__Z") != 0) return {};
    int status = 0;
    char* got = abi::__cxa_demangle(symbol.c_str() + 1, nullptr, nullptr, &status);
    std::string name = got && status == 0 ? got : "";
    ::free(got);
    // Every function's name carries its parameter list, and nothing else's
    // has one -- a variable of a function type is still named without it.
    if (name.find('(') != std::string::npos) return {};
    return name;
}

std::vector<std::string> ObjCBridge::unansweredCxxVariables() const {
    std::vector<std::string> left;
    for (const Import& imp : loader_.imports()) {
        if (imp.sites.empty() || imp.symbol.compare(0, 3, "__Z") != 0) continue;
        // A site that still holds the trap the loader put there is one no
        // bind reached.
        if (memory_.read<uint32_t>(imp.sites.front()) != imp.trap_addr) continue;
        if (cxxVariableName(imp.symbol).empty()) continue;
        left.push_back(imp.symbol);
    }
    return left;
}

// A variable the guest asks for by name and does not import: what an import of
// that name would have been bound to, made now. dlsym on a device finds every
// variable of every library the process has -- a source type of libdispatch's,
// a rectangle, a number, environ -- and here each of them exists only once a
// guest wants it. One address a name for the session, as a constant that is
// compared by identity needs. Nought for a name nothing binds, a function's
// among them.
uint32_t ObjCBridge::variableNamed(const std::string& name) {
    if (name.empty() || name.compare(0, 5, "OBJC_") == 0) return 0;
    auto made = named_cells_.find(name);
    if (made != named_cells_.end()) return made->second;
    const uint32_t site = allocGuest(4);
    if (!site) return 0;
    memory_.write<uint32_t>(site, 0);
    const Import asked{"_" + name, "", 0, {site}, {}, false};
    bindDataSymbols(&asked);
    const uint32_t at = memory_.read<uint32_t>(site);
    if (!at) return 0;
    named_cells_.emplace(name, at);
    NSLog(@"ios32: the guest asked dlsym for %s, which it does not import; "
          @"answered at %#x", name.c_str(), at);
    return at;
}

int ObjCBridge::bindDataSymbols(const Import* asked) {
    // NSString constants: the guest holds a pointer to the variable and loads
    // the object out of it, so the slot has to contain a handle.
    //
    // These must be the framework's own constants, not strings that merely look
    // right: EAGL compares the drawable-properties dictionary against them by
    // identity in places, and a plausible-looking substitute silently produces
    // a renderbuffer with no storage.
    static const struct {
        const char* symbol;
        NSString* (*get)();
    } kStrings[] = {
#if TARGET_OS_IPHONE
        {"_kEAGLColorFormatRGBA8", []() -> NSString* { return kEAGLColorFormatRGBA8; }},
        {"_kEAGLColorFormatRGB565", []() -> NSString* { return kEAGLColorFormatRGB565; }},
        {"_kEAGLDrawablePropertyColorFormat",
         []() -> NSString* { return kEAGLDrawablePropertyColorFormat; }},
        {"_kEAGLDrawablePropertyRetainedBacking",
         []() -> NSString* { return kEAGLDrawablePropertyRetainedBacking; }},
        {"_UITrackingRunLoopMode", []() -> NSString* { return UITrackingRunLoopMode; }},
#endif
        // Every mode a run loop is scheduled in. Unity arms its display link in
        // the common modes, and a nil mode there is not a source that runs in
        // no mode: -addToRunLoop:forMode: copies the name it is given and takes
        // the process down on the copy, one call after the splash screen comes
        // off. The whole family is here because which one an app names is its
        // own choice and they fail the same way.
        {"_NSDefaultRunLoopMode", []() -> NSString* { return NSDefaultRunLoopMode; }},
        {"_NSRunLoopCommonModes", []() -> NSString* { return NSRunLoopCommonModes; }},
        {"_kCFRunLoopDefaultMode", []() -> NSString* { return (NSString*)kCFRunLoopDefaultMode; }},
        {"_kCFRunLoopCommonModes", []() -> NSString* { return (NSString*)kCFRunLoopCommonModes; }},
        // iAd's banner size identifiers, which are the one case in this table
        // where the framework's own constant is not available and not the
        // point. iAd was withdrawn, and the ADBannerView a guest gets is the
        // stand-in that never loads (see Ios32ADBannerView). What the
        // identifiers still have to be is *some* distinct, non-nil strings,
        // because the app reads them before it ever touches a banner -- it
        // hands them to -setRequiredContentSizeIdentifiers: and compares
        // -currentContentSizeIdentifier against them -- and an unbound one is
        // a fault where a dead ad network should have been a blank rectangle.
        // Five of the staged apps import all four. The deprecated spelling and
        // the one that replaced it are the same value here because they were
        // the same value there -- 320x50 *is* the portrait banner and was
        // renamed, not redefined -- so an app that sets one and compares the
        // other still agrees with itself.
        {"_ADBannerContentSizeIdentifier320x50", []() -> NSString* { return @"320x50"; }},
        {"_ADBannerContentSizeIdentifier480x32", []() -> NSString* { return @"480x32"; }},
        {"_ADBannerContentSizeIdentifierPortrait", []() -> NSString* { return @"320x50"; }},
        {"_ADBannerContentSizeIdentifierLandscape", []() -> NSString* { return @"480x32"; }},
        // MediaPlayer's preload notification, from before the load state had
        // one of its own; withdrawn in iOS 9 with the rest of the 3.1 API. The
        // stand-in player posts it when the movie is ready to play, which is
        // when it was posted. Its own name, as every one of the player's names
        // is: no MediaPlayer of today exports it (MPMediaPlayback.h names it
        // only as superseded), so reading it by name found nothing and fell
        // back to the name anyway. The stand-in posts the same string.
        {"_MPMoviePlayerContentPreloadDidFinishNotification",
         []() -> NSString* { return @"MPMoviePlayerContentPreloadDidFinishNotification"; }},
        // Private frameworks' keys and names, which an app of this era read
        // out of GraphicsServices, AppleAccount, MediaToolbox and IOSurface's
        // accelerator. Every call they are handed to is answered as not
        // available, so what each must be is a distinct, non-nil string --
        // its own name, as the frameworks spelled most of them -- that a
        // dictionary can hold and a notification centre can be told about.
        {"_kGSEventHardwareKeyboardAvailabilityChangedNotification",
         []() -> NSString* { return @"GSEventHardwareKeyboardAvailabilityChangedNotification"; }},
        {"_kAOSAccountEnabledDataclassesKey", []() -> NSString* { return @"AOSAccountEnabledDataclasses"; }},
        {"_kAOSAccountNameKey", []() -> NSString* { return @"AOSAccountName"; }},
        {"_kFigJPEGCacheInputSurface", []() -> NSString* { return @"FigJPEGCacheInputSurface"; }},
        {"_kFigJPEGHighSpeedDecode", []() -> NSString* { return @"FigJPEGHighSpeedDecode"; }},
        {"_kIOSurfaceAcceleratorForceMaxSpeedKey", []() -> NSString* { return @"IOSurfaceAcceleratorForceMaxSpeed"; }},
        {"_kAOSAccountDataclassPropAPSEnvKey", []() -> NSString* { return @"AOSAccountDataclassPropAPSEnv"; }},
        {"_kAOSAccountDataclassPropAuthMechanismKey", []() -> NSString* { return @"AOSAccountDataclassPropAuthMechanism"; }},
        {"_kAOSAccountDataclassPropHostnameKey", []() -> NSString* { return @"AOSAccountDataclassPropHostname"; }},
        {"_kAOSAccountDataclassPropUriSchemeKey", []() -> NSString* { return @"AOSAccountDataclassPropUriScheme"; }},
        {"_kAOSAccountDataclassPropertiesKey", []() -> NSString* { return @"AOSAccountDataclassProperties"; }},
        {"_kAOSAccountPersonIDKey", []() -> NSString* { return @"AOSAccountPersonID"; }},
        {"_kAOSAccountTokensDictKey", []() -> NSString* { return @"AOSAccountTokensDict"; }},
        {"_kAOSAccountUserInfoKey", []() -> NSString* { return @"AOSAccountUserInfo"; }},
        {"_kAOSTokenInternalKey", []() -> NSString* { return @"AOSTokenInternal"; }},
        {"_kAOSTokenTypeAvailableAfterFirstUnlock", []() -> NSString* { return @"AOSTokenTypeAvailableAfterFirstUnlock"; }},
        {"_kAOSTokenTypeAvailableAlways", []() -> NSString* { return @"AOSTokenTypeAvailableAlways"; }},
        {"_kAOSTokenTypeKey", []() -> NSString* { return @"AOSTokenType"; }},
        {"_kAOSTokenValueKey", []() -> NSString* { return @"AOSTokenValue"; }},
        {"_kAccountChildAccounts", []() -> NSString* { return @"AccountChildAccounts"; }},
        {"_kAccountClass", []() -> NSString* { return @"AccountClass"; }},
        {"_kAccountDisplayName", []() -> NSString* { return @"AccountDisplayName"; }},
        {"_kAccountProvisionedDataclasses", []() -> NSString* { return @"AccountProvisionedDataclasses"; }},
        {"_kAccountShortTypeString", []() -> NSString* { return @"AccountShortTypeString"; }},
        {"_kAccountType", []() -> NSString* { return @"AccountType"; }},
        {"_kAccountTypeString", []() -> NSString* { return @"AccountTypeString"; }},
        {"_kAccountUsername", []() -> NSString* { return @"AccountUsername"; }},
        {"_kAppleAccountType", []() -> NSString* { return @"AppleAccount"; }},
        {"_kMobileMeAccountType", []() -> NSString* { return @"MobileMeAccount"; }},
        {"_kLockdownCheckpointDomainKey", []() -> NSString* { return @"com.apple.mobile.lockdown_checkpoint"; }},
        {"_kLockdownFairPlayIDKey", []() -> NSString* { return @"FairPlayID"; }},
        {"_kCAFilterMultiplyGradient", []() -> NSString* { return @"multiplyGradient"; }},
        {"_ISITunesSyncBeganNotification", []() -> NSString* { return @"ISITunesSyncBeganNotification"; }},
        // CoreMIDI's property names, which are short words: what the framework
        // spells them as, so a property read through MIDIObjectGet...Property
        // reaches the real one.
        {"_kMIDIPropertyName", []() -> NSString* { return @"name"; }},
        {"_kMIDIPropertyManufacturer", []() -> NSString* { return @"manufacturer"; }},
        {"_kMIDIPropertyModel", []() -> NSString* { return @"model"; }},
        {"_kMIDIPropertyUniqueID", []() -> NSString* { return @"uniqueID"; }},
        {"_kMIDIPropertyDriverOwner", []() -> NSString* { return @"driver"; }},
        {"_kMIDIPropertyIsBroadcast", []() -> NSString* { return @"isBroadcast"; }},
        {"_kMIDIPropertyDisplayName", []() -> NSString* { return @"displayName"; }},
    };

    // What a keychain query is made of. The same shape as the constants above
    // -- an object the guest loads out of a variable -- and the same reason for
    // insisting on the framework's own rather than a lookalike: a query
    // dictionary is keyed by identity. Named here and resolved by name at run
    // time, because the host links no Security of its own; the list stays
    // explicit because nothing about a symbol's name says whether the variable
    // holds an object, a struct or a double, and the neighbouring
    // kCFTypeDictionaryValueCallBacks is a struct.
    //
    // Unbound they read back as zero, and the first thing a keychain wrapper
    // does is build a dictionary out of them: a launch ends on a nil dictionary
    // key several layers below anything the app itself wrote.
    // Notification names, which are numerous enough to deserve a rule where the
    // constants above deserve a list -- and whose absence is worse than most,
    // because a name that reads back as nil is not a narrower filter but no
    // filter at all. Unity's DisplayManager observes the two screen
    // notifications, and unbound it was woken by every notification the whole
    // process posts: it pulled its own display connection down moments after
    // the block that built it, and the guest's keyboard delegate spent the
    // launch being told the user defaults had changed.
    //
    // The convention is the framework's own and has no exceptions, but what
    // comes back is asked whether it is a string all the same, so a symbol that
    // merely ends in the same letters is left as it was.
    //
    // NSError's vocabulary earns the same rule, and needs it more than any
    // notification does: a userInfo key that reads back as nil is not a
    // missing entry, it is a raise. -[SLPClient relocalizeError:] files the
    // localised text under NSLocalizedDescriptionKey, so every request
    // Scoreloop's dead servers refuse ended in "key cannot be nil" -- thrown
    // from inside NSURLConnection's own didFail callback, which abandoned the
    // guest's delegate halfway and left CFNetwork to crash draining the pool
    // it had wrapped the call in.
    auto byConvention = [](const char* name) -> id {
        // The families whose members are all NSString constants. Foundation
        // spells the description key without "Error" in it, so the error
        // vocabulary needs both of the last two to be covered.
        static const char* const kSuffixes[] = {"Notification", "ErrorDomain",
                                                "ErrorKey", "DescriptionKey"};
        bool family = false;
        const size_t n = strlen(name);
        for (const char* suffix : kSuffixes) {
            const size_t s = strlen(suffix);
            if (n > s && strcmp(name + n - s, suffix) == 0) family = true;
        }
        if (!family) return nil;
        void** slot = static_cast<void**>(dlsym(RTLD_DEFAULT, name));
        id value = slot ? (id)*slot : nil;
        // Walked, not asked. The name is the only evidence that this symbol
        // holds an object at all: dlsym answers for every global that ends in
        // the same letters, including ones that are a struct, a scalar or a
        // function, and dereferencing one of those yields a word that is not a
        // pointer. -isKindOfClass: on it dispatches through that word and ends
        // the host, in libobjc, before a single guest instruction has run.
        return classDescendsFrom(nativeClassOf(value), NSString.class) ? value
                                                                      : nil;
    };
    auto namedObject = [&](const std::string& symbol) -> id {
        if (symbol.empty() || symbol[0] != '_') return nil;
        const char* name = symbol.c_str() + 1;
        // Asking for the class runs +[NSMergePolicy initialize], which is what
        // fills the five variables named in the list above. Without it the
        // dlsym below finds the variable and reads the nil still in it.
        static const char kPolicy[] = "MergePolicy";
        const size_t len = strlen(name), tail = sizeof kPolicy - 1;
        if (len > tail && strcmp(name + len - tail, kPolicy) == 0) {
            if (Class policy = objc_getClass("NSMergePolicy")) [policy class];
        }
        for (const char* s : kNamedObjects) {
            if (strcmp(s, name) != 0) continue;
            // The variable's address, so the object is one dereference further on.
            void** slot = static_cast<void**>(dlsym(RTLD_DEFAULT, name));
            return slot ? (id)*slot : nil;
        }
        return byConvention(name);
    };
    // And everything else a framework exports that turns out to hold an
    // object. The lists above name what has to be exact; this asks the symbol
    // itself, which is only answerable now that a pointer can be inspected
    // without being messaged -- nativeClassOf reads the isa through
    // vm_read_overwrite and compares it against the classes this process has
    // registered, so a variable that holds a struct, a double or a function
    // is rejected by reading it rather than by crashing on it.
    //
    // The lists were never going to be finished. A guest's keychain wrapper
    // can file its query under kSecAttrGeneric and kSecAttrLabel, two names out of
    // the same family as the twelve already spelled out here, and a nil key is
    // a raise: such a guest reaches -[NSDictionaryM setObject:forKey:] and gets "key
    // cannot be nil" thrown through it, which ends
    // application:didFinishLaunchingWithOptions: and leaves a white window.
    //
    // Only consulted for symbols nothing above claimed, so it can never
    // override an exact answer with a guess -- kCFTypeDictionaryValueCallBacks
    // is a struct whose first field is a zero, and _NSConcreteStackBlock is a
    // cell whose address is the whole point of it.
    uint64_t inspected = 0, inspect_nanos = 0;
    auto byInspection = [&](const std::string& symbol) -> id {
        if (symbol.size() < 2 || symbol[0] != '_') return nil;
        // Not a class reference. bindClasses has already written the handle
        // for every one of these into the same import sites this loop writes
        // to, and _OBJC_CLASS_$_NSObject passes an inspection honestly: a
        // class's first word is its metaclass, and a metaclass is a registered
        // class like any other. Answering here overwrote all of them with a
        // cell address, so every superclass field in the guest's own class list
        // stopped being a handle -- a guest registered none of its classes and
        // stopped on the first message it sent.
        if (strncmp(symbol.c_str() + 1, "OBJC_", 5) == 0) return nil;
        // Timed, because this is the one thing in this loop that runs per
        // import and asks the system a question. dlsym(RTLD_DEFAULT) searches
        // every loaded image, and a name nothing exports -- which most of a
        // guest's imports are -- costs 26.8 microseconds here and more on a
        // phone with more images. The bind can be two seconds of a guest's launch
        // and this is the candidate.
        const uint64_t began = mach_absolute_time();
        void** slot = static_cast<void**>(dlsym(RTLD_DEFAULT, symbol.c_str() + 1));
        ++inspected;
        inspect_nanos += mach_absolute_time() - began;
        if (!slot) return nil;
        id value = (id)*slot;
        return nativeClassOf((void*)value) ? value : nil;
    };
    // The constants that are a double rather than an object, read out of the
    // framework rather than written down: the type is eight bytes on both
    // sides, so the host's own number is the answer. Unbound, a request for
    // the best available fix is a request for whatever an import trap means.
    static const char* const kNamedDoubles[] = {
        "kCLLocationAccuracyBestForNavigation", "kCLLocationAccuracyBest",
        "kCLLocationAccuracyNearestTenMeters",  "kCLLocationAccuracyHundredMeters",
        "kCLLocationAccuracyKilometer",         "kCLLocationAccuracyThreeKilometers",
        "kCLDistanceFilterNone",            "kCLHeadingFilterNone",
    };

    int bound = 0;
    // Filled after the walk, because a function in one is a trap made for it,
    // which is appended to what is walked.
    std::vector<std::pair<uint32_t, std::string>> callback_records;
    // The same, because the tables of one come with the C++ runtime's records.
    struct Stream {
        uint32_t addr;
        int which;
        bool wide;
    };
    std::vector<Stream> streams;
    const struct {
        const Import *first, *last;
        const Import* begin() const { return first; }
        const Import* end() const { return last; }
    } walked = {asked ? asked : loader_.imports().data(),
                asked ? asked + 1 : loader_.imports().data() + loader_.imports().size()};
    for (const Import& imp : walked) {
        // Before anything asks dlsym, because dlsym answers only for images
        // this process has. Every rule below ends in one -- the exact lists,
        // byConvention and byInspection alike -- so a constant belonging to a
        // framework the launcher does not link is not a hard question here, it
        // is no question at all: the symbol is simply absent and the guest
        // gets its import trap.
        //
        // The guest's own bind says where it came from, and bindClasses has
        // been loading libraries off that record all along; this is the same
        // record read for the other half of what a bind can name. The suffix
        // rule below is what would have caught these -- they all end in
        // ErrorDomain -- and it never got the chance. A Swift app can carry a
        // libswiftCoreBluetooth that imports _CBErrorDomain and
        // _CBATTErrorDomain and no CoreBluetooth class at all, a
        // libswiftContacts that imports _CNErrorDomain the same way, and a
        // libswiftCoreLocation that imports _kCLErrorDomain -- so bindClasses
        // never has a reason to bring any of those three frameworks in, and an
        // NSError built with a nil domain raises where it is built.
        //
        // Only when the symbol cannot already be found, so a library nothing
        // needs is never opened. Tried once per library; see loadImportLibrary.
        if (!imp.library.empty() && imp.symbol.size() > 1 &&
            imp.symbol[0] == '_' &&
            !dlsym(RTLD_DEFAULT, imp.symbol.c_str() + 1)) {
            loadImportLibrary(imp.library, imp.symbol.c_str());
        }
        // First, so that a constant whose width is the whole problem can never
        // be answered by one of the general rules further down. Half of these
        // would be looked at by byConvention, which asks what the variable
        // holds and is right to refuse them, and the other half would reach
        // byInspection and be refused there for the same reason -- but a rule
        // that answers by reading a variable is one apology away from
        // answering a uint32_t named UIAccessibilityScreenChangedNotification,
        // and being ahead of it costs nothing.
        if (uint32_t at = bindSizedConstant(imp.symbol)) {
            for (size_t i = 0; i < imp.sites.size(); ++i)
                memory_.write<uint32_t>(imp.sites[i], at + imp.addend(i));
            ++bound;
            continue;
        }
        // A framework class's ivar offset, which is not the framework's to
        // give any more: the cell holds the offset of a slot the guest's own
        // subclasses carry, filled in by layOutFrameworkIvars once every
        // import has been seen. See frameworkIvarCell.
        if (uint32_t cell = frameworkIvarCell(imp.symbol)) {
            for (size_t i = 0; i < imp.sites.size(); ++i)
                memory_.write<uint32_t>(imp.sites[i], cell + imp.addend(i));
            ++bound;
            continue;
        }
        // The empty array and dictionary that clang names for @[] and @{}.
        // Each symbol is a variable holding the object, not the object --
        // CoreFoundation's `NSDictionary *const __NSDictionary0__` -- and the
        // guest's code loads the site and then loads through it. So every site
        // is given a cell holding the handle of Foundation's own empty
        // singleton. Given the handle itself, the second load read the handle
        // page, which answers a class: FBAudienceNetwork kept the class
        // __NSDictionary0 as its configuration, and its category's
        // -integerForKey:orDefault: was an unknown selector on a class.
        if (imp.symbol == "___NSArray0__" || imp.symbol == "___NSDictionary0__") {
            id empty = imp.symbol == "___NSArray0__" ? (id)[NSArray array] : (id)[NSDictionary dictionary];
            const uint32_t cell = allocGuest(4);
            if (!cell) continue;
            memory_.write<uint32_t>(cell, handleFor((void*)empty));
            for (size_t i = 0; i < imp.sites.size(); ++i)
                memory_.write<uint32_t>(imp.sites[i], cell + imp.addend(i));
            ++bound;
            continue;
        }
        // libxml2's variables, which both sides read and write: the cell is the
        // libxml2 bridge's, and libxml2 itself is told what it says before a
        // call.
        if (const uint32_t at = libc_.xmlVariable(imp.symbol, loader_)) {
            for (size_t i = 0; i < imp.sites.size(); ++i)
                memory_.write<uint32_t>(imp.sites[i], at + imp.addend(i));
            ++bound;
            continue;
        }
        uint32_t size = 0;
        for (const auto& e : kStrings) {
            if (imp.symbol == e.symbol) size = 4;
        }
        id named = namedObject(imp.symbol);
        if (named) size = 4;
        // A token whose only documented value is "the default", and which
        // SecRandomCopyBytes takes anything for: the header says an
        // unrecognised source means kSecRandomDefault is used. So nil is not a
        // stand-in here, it is the answer -- and it is the one value the guest
        // can hold in four bytes without a pointer being truncated into it.
        // Unbound it was an import trap, and the first thing a guest does with
        // it is pass it straight back.
        const bool zero_word_const = imp.symbol == "_kSecRandomDefault";
        if (zero_word_const) size = 4;
        bool zero_struct = imp.symbol == "_CGPointZero" || imp.symbol == "_CGSizeZero";
        bool zero_rect = imp.symbol == "_CGRectZero";
        // <fenv.h>'s default environment: an armv7 fenv_t is the FPSCR and
        // three reserved words, and the default FPSCR is zero. See the fenv
        // family in the libc bridge, which reads it back as one.
        bool zero_fenv = imp.symbol == "__FE_DFL_ENV";
        bool word = imp.symbol == "___stack_chk_guard" ||
                    // The resolver's last error, an int the guest reads after a
                    // gethostbyname that failed. Zero until something sets it.
                    imp.symbol == "_h_errno" ||
                    imp.symbol == "__objc_empty_cache" ||
                    imp.symbol == "__objc_empty_vtable" ||
                    imp.symbol == "__dispatch_main_q" ||
                    imp.symbol == "__NSConcreteStackBlock" ||
                    // The other two storage classes a literal can have, named
                    // here for the reason the stack one is: fifteen of the
                    // twenty-six staged apps import the global one, and left
                    // to byInspection it resolves to something quite wrong.
                    // `_NSConcreteGlobalBlock` is declared as an array, so the
                    // symbol's address *is* the class -- and byInspection
                    // reads a word through it, which for a class is its
                    // metaclass. The guest then had a handle to the metaclass
                    // of the block class in every global literal's first word.
                    imp.symbol == "__NSConcreteGlobalBlock" ||
                    imp.symbol == "__NSConcreteMallocBlock" ||
                    imp.symbol == "__ZNSs4_Rep11_S_terminalE" ||
                    // The wide string's terminator, a wchar_t of zero: a word.
                    imp.symbol == "__ZNSbIwSt11char_traitsIwESaIwEE4_Rep11_S_terminalE";
        // libdispatch's source types, its concurrent queue attribute and its
        // empty data object, which are variables whose *address* is the value:
        // <dispatch/source.h> defines DISPATCH_SOURCE_TYPE_TIMER as
        // `&_dispatch_source_type_timer`, <dispatch/queue.h>
        // DISPATCH_QUEUE_CONCURRENT as the address of the attribute and
        // <dispatch/data.h> DISPATCH_DATA_EMPTY as the address of the empty
        // one, so nothing is ever read through any of them and identity is the
        // whole of what they carry.
        //
        // Every source type is here, not only the one this bridge answers, and
        // that is deliberate. Left as import traps the guest faults on the load
        // that takes the address, with the pc somewhere in its own code and
        // nothing saying what it wanted; bound, it reaches
        // dispatch_source_create, which refuses by name and says which type was
        // asked for. Guests ask for vnode and proc sources, and a guest that
        // carries its own libswiftDispatch names the rest.
        //
        // Enumerated rather than collected one app at a time: this is every
        // type <dispatch/source.h> declares, and a test reads the header and
        // says so, because a list grown from what the staged apps happen to
        // import is a list that never finishes.
        //
        // The same argument covers dispatch_data_empty: the address is what
        // DISPATCH_DATA_EMPTY is, and a guest that then does something with it
        // reaches a dispatch_data_* call nothing here answers, which traps with
        // its own name on it. Binding the variable does not claim the data API;
        // it moves the refusal to the call that wanted it.
        const char* source_type = nullptr;
        for (const auto& t : kSourceTypes) {
            if (imp.symbol == t.symbol) source_type = t.spelling;
        }
        const bool dispatch_token =
            source_type != nullptr ||
            imp.symbol == "__dispatch_queue_attr_concurrent" ||
            imp.symbol == "__dispatch_data_empty" ||
            imp.symbol == "__dispatch_data_destructor_free" ||
            imp.symbol == "__dispatch_data_destructor_munmap";
        if (dispatch_token) word = true;
        // Mach's two, which are variables and not calls. The task port is a
        // name in this process's own port space and the guest only ever passes
        // it back to a Mach call this side makes, so what it holds does not
        // have to be the host's -- but a guest that compares it against
        // MACH_PORT_NULL must not see zero, which is what an unbound import
        // reads as once something writes through the trap.
        const bool mach_task = imp.symbol == "_mach_task_self_";
        // And the page size the guest's own allocator rounds to. armv7 iOS is
        // four kilobytes; this host is sixteen, and answering with the host's
        // would have the guest round its own heap to pages it does not have.
        // The kernel's page is the same four kilobytes on an iPhone 5, under
        // the names iOS 7 added for it.
        const bool page_size = imp.symbol == "_vm_page_size" ||
                               imp.symbol == "_vm_page_mask" ||
                               imp.symbol == "_vm_page_shift" ||
                               imp.symbol == "_vm_kernel_page_size" ||
                               imp.symbol == "_vm_kernel_page_mask" ||
                               imp.symbol == "_vm_kernel_page_shift";
        if (mach_task || page_size) word = true;
        bool dbl = imp.symbol == "_kCFAbsoluteTimeIntervalSince1970";
        const double* named_double = nullptr;
        if (imp.symbol.size() > 1 && imp.symbol[0] == '_') {
            for (const char* d : kNamedDoubles) {
                if (strcmp(imp.symbol.c_str() + 1, d) != 0) continue;
                named_double = static_cast<const double*>(dlsym(RTLD_DEFAULT, d));
            }
        }
        // The representation every empty std::string points at, shared by all
        // of them and owned by none. Guest code that default-constructs a
        // string does so inline -- it takes this address, steps over the
        // header and keeps the result -- so leaving it an import trap gives
        // every empty string characters in a page that holds no characters.
        // Zeros are the whole definition: no length, no capacity, and a
        // refcount that stays where it is because nothing may free this.
        // The C library's character tables, laid out the way the guest reads
        // them.
        //
        // isalpha() and its family are not calls on this system. <ctype.h>
        // inlines them into a load out of _DefaultRuneLocale.__runetype[c] --
        // so the *layout* of that struct is part of the ABI, and it is not the
        // same in 32 and 64 bits: the two function pointers before the tables
        // are four bytes each in the guest and eight here, which moves every
        // table. Left unbound entirely, as it was, the guest reads an import
        // trap and every character is of no class at all.
        //
        // OpenCV shows it at its least obvious. It registers its types from
        // static initialisers, cvRegisterType checks that a type name starts
        // with isalpha() or '_', and "CvSeq" fails that -- so the initialisers
        // end in OpenCV's own error path, which is a deliberate store to
        // address zero, and the app runs on with half a library until it
        // crashes in its own code, far from the cause.
        // An AddressBook property identifier. The book itself is refused --
        // see the _AB family in cg_bridge.mm, and the reason there -- but a
        // refusal only covers the calls: these constants are read, not called,
        // and an unbound one faults on the load before the guest ever reaches
        // the call that would have been turned away. A property number the
        // guest then hands to ABRecordCopyValue, which answers nothing
        // whatever it is given, so zero is as true here as the real value.
        // Where the book is the system's (address_book.mm) it is the real one.
        bool address_book_property =
            imp.symbol == "_kABPersonEmailProperty" ||
            (imp.symbol.compare(0, 4, "_kAB") == 0 &&
             imp.symbol.find("Property") != std::string::npos);
        if (address_book_property) size = 4;
        // CoreFoundation's three constants that are neither an object nor a
        // number: the default allocator, which every Create call is handed,
        // and the two callback tables an array or a dictionary is made with.
        //
        // All three worked before they were named here, and worked by
        // accident: the trap page is mapped read-only and zero-filled, so the
        // *value* of kCFAllocatorDefault read as the null that means "the
        // default allocator", and the *address* of a callbacks table read as
        // the non-null that cg_bridge takes to mean the CFType ones. Bound
        // now because a thing that works because of how an unrelated page
        // happens to be mapped is not a decision anybody took, and the first
        // change to that page would have broken three apps at once with
        // nothing to connect them.
        //
        // The allocators have been told apart since: the default one is
        // still that null, and allocatorConstant says what word each of the
        // others holds.
        uint32_t allocator_word = 0;
        const bool cf_allocator = allocatorConstant(imp.symbol, &allocator_word);
        // The records of callbacks a container of objects is made with. They
        // are told by their address where a guest passes one, and are filled
        // once the walk over the imports is done.
        bool cf_callbacks = imp.symbol == "_kCFTypeArrayCallBacks" ||
                            imp.symbol == "_kCFTypeDictionaryKeyCallBacks" ||
                            imp.symbol == "_kCFTypeDictionaryValueCallBacks" ||
                            imp.symbol == "_kCFTypeSetCallBacks" ||
                            imp.symbol == "_kCFCopyStringDictionaryKeyCallBacks" ||
                            imp.symbol == "_kCFCopyStringSetCallBacks" ||
                            imp.symbol == "_kCFTypeBagCallBacks" ||
                            imp.symbol == "_kCFCopyStringBagCallBacks";
        if (cf_allocator) size = 4;
        if (cf_callbacks) size = 32;
        bool rune_locale = imp.symbol == "__DefaultRuneLocale";
        if (rune_locale) size = kGuestRuneLocaleSize;
        // The environment as an array the guest can walk. getenv is answered
        // one name at a time and keeps the guest's own names on the guest's
        // side; this is the same environment seen whole, which is what a
        // caller that scans for a prefix needs. Four bytes here because the
        // variable holds a pointer; the array itself is built below.
        const bool environ_array = imp.symbol == "_environ";
        if (environ_array) size = 4;
        // The signals' names, as kill -l spells them, and their descriptions:
        // each symbol *is* the array of NSIG pointers rather than a pointer to
        // one, so the cell is the array itself. Same table on this host.
        const bool signal_names = imp.symbol == "_sys_signame" || imp.symbol == "_sys_siglist";
        if (signal_names) size = NSIG * 4;
        // tzname, two pointers to the zone's standard and daylight names, as
        // tzset leaves them -- the guest's zone's (LibcBridge::guestZone),
        // and written again when that changes; and bootstrap_port, the
        // task's bootstrap port, which a guest passes to bootstrap_look_up and
        // nothing here reads.
        const bool tz_names = imp.symbol == "_tzname";
        if (tz_names) size = 8;
        const bool bootstrap = imp.symbol == "_bootstrap_port";
        if (bootstrap) size = 4;
        // Three plain values: sys_nerr, the length of sys_errlist; __mb_cur_max,
        // the widest character of the C locale every guest has here, one
        // byte; and __res, the legacy resolver state, which a guest hands to
        // res_9_ninit and nothing here reads back -- zeroes, sized well past
        // the 552 bytes armv7's struct __res_state is.
        const bool errno_count = imp.symbol == "_sys_nerr";
        const bool mb_cur_max = imp.symbol == "___mb_cur_max";
        if (errno_count || mb_cur_max) size = 4;
        if (imp.symbol == "__res") size = 1024;
        // getopt's variables, which _getopt reads and writes in place. optind
        // and opterr start at 1, as libc's do.
        const bool getopt_cell = imp.symbol == "_optind" || imp.symbol == "_opterr" ||
                                 imp.symbol == "_optopt" || imp.symbol == "_optarg" ||
                                 imp.symbol == "_optreset";
        if (getopt_cell) size = 4;
        // AddressBook's two record kinds, CFNumbers of 0 and 1. Made here
        // rather than read out of the framework, which the launcher does not
        // load: the values are the documented ones and never change.
        if (imp.symbol == "_kABPersonKindPerson" || imp.symbol == "_kABPersonKindOrganization") {
            const int kind = imp.symbol == "_kABPersonKindOrganization" ? 1 : 0;
            static const int values[2] = {0, 1};
            static CFNumberRef kinds[2] = {CFNumberCreate(nullptr, kCFNumberIntType, &values[0]),
                                           CFNumberCreate(nullptr, kCFNumberIntType, &values[1])};
            named = (id)kinds[kind];
            size = 4;
        }
        // Values computed rather than read from a framework the launcher may
        // not load: MapKit's null and world rects and the world's size, in
        // map points; os_log's default log, a cell named for itself; ICU's
        // table of how many trail bytes each UTF-8 lead byte has, from the
        // ICU of the guest's era, which still counted five- and six-byte
        // forms.
        const bool map_null = imp.symbol == "_MKMapRectNull";
        const bool map_world = imp.symbol == "_MKMapRectWorld";
        const bool map_size = imp.symbol == "_MKMapSizeWorld";
        if (map_null || map_world) size = 32;
        if (map_size) size = 16;
        const bool os_log_default = imp.symbol == "__os_log_default";
        if (os_log_default) size = 16;
        const bool trail_bytes = imp.symbol == "_utf8_countTrailBytes";
        if (trail_bytes) size = 256;
        // kIOMasterPortDefault is the null port, as it is on iOS; an empty
        // JSClassDefinition is seventeen words of zero here; sys_errlist is
        // the array of sys_nerr messages, each the guest's own copy; timezone
        // is the seconds west of UTC tzset leaves and daylight whether the
        // zone has summer time, both the guest's zone's as tzname is; UIApp
        // is the application.
        const bool zero_word = imp.symbol == "_kIOMasterPortDefault";
        if (zero_word) size = 4;
        if (imp.symbol == "_kJSClassDefinitionEmpty") size = 68;
        const bool errlist = imp.symbol == "_sys_errlist";
        if (errlist) size = static_cast<uint32_t>(sys_nerr) * 4;
        const bool tz_offset = imp.symbol == "_timezone";
        if (tz_offset) size = 4;
        const bool tz_daylight = imp.symbol == "_daylight";
        if (tz_daylight) size = 4;
        // CommonCrypto's Diffie-Hellman group, a pointer to its parameters
        // on the guest's iOS and gone from today's: the cell holds a token
        // for the bridge's own (LibcBridge::dhGroupToken), which CCDHCreate
        // is handed back.
        const bool dh_group = imp.symbol == "_kCCDHRFC3526Group5";
        if (dh_group) size = 4;
#if TARGET_OS_IPHONE
        if (imp.symbol == "_UIApp") {
            named = (id)[UIApplication sharedApplication];
            size = 4;
        }
#endif
        // The C locale as an object, which a guest passes to the _l calls
        // that every one here ignores: an address is all it has to be.
        if (imp.symbol == "__c_locale") size = 64;
        // sqlite3_temp_directory, a char* the guest may point at a directory of
        // its own. The host's SQLite keeps its temporary files where it always
        // has; the variable is somewhere to write, read back as written.
        if (imp.symbol == "_sqlite3_temp_directory") size = 4;
        // The isa every CFSTR carries. The literals themselves are already
        // answered -- bindConstantStrings turns each __cfstring entry into a
        // handle -- but the class they point at is a symbol of its own, and a
        // guest that builds a string by hand, or merely takes the address to
        // store it, reads it. Left unbound it is an import trap, and reading a
        // trap is a fault in a static initialiser.
        bool cfstring_class =
            imp.symbol == "___CFConstantStringClassReference";
        if (cfstring_class) {
            size = 4;
            // The class the runtime really uses for a compiled-in literal,
            // read off a CFSTR of this side's own rather than asked for by
            // its name (runtime_classes.h). If none could be read the cell
            // stays zero, which is still a readable word and still better
            // than a trap.
            if (Class k = ios32::constantStringClass()) named = (id)k;
        }
        // The representation every empty string points at, for both character
        // types. Sixteen bytes either way: libstdc++ declares the storage as
        // enough size_types to hold the twelve-byte header and one character,
        // and the wide character's four bytes round to the same word count the
        // narrow one's single byte does. A guest with a wstring has an inlined
        // destructor that compares the string's pointer minus twelve against
        // this symbol -- which is where the twelve is from.
        bool empty_rep =
            imp.symbol == "__ZNSs4_Rep20_S_empty_rep_storageE" ||
            imp.symbol == "__ZNSbIwSt11char_traitsIwESaIwEE4_Rep20_S_empty_rep_storageE";
        bool max_size = imp.symbol == "__ZNSs4_Rep11_S_max_sizeE";
        bool wide_max_size =
            imp.symbol == "__ZNSbIwSt11char_traitsIwESaIwEE4_Rep11_S_max_sizeE";
        if (wide_max_size) size = 4;
        if (empty_rep) size = 16;
        if (max_size) size = 4;
        // npos, where the guest imports it rather than folding it. See
        // basicStringConstant.
        uint32_t string_constant = 0;
        const bool has_string_constant = basicStringConstant(imp.symbol, &string_constant);
        if (has_string_constant) size = 4;
        // std::cout, std::cerr and std::clog. Laid out as real ostreams rather
        // than left as a cell of zeroes: an unbound one is a null vptr, and
        // `std::endl` is inlined as "load the vptr, take the word three in
        // front of it, add" -- so ending a line on one is a read at -12 and a
        // dead thread. A camera-tracking SDK logs to std::cerr from the
        // thread carrying camera frames. See LibcBridge::layOutStandardStream.
        // std::cin too, laid out the same way: an istream whose basic_ios
        // has no streambuf, so every extraction from it meets end-of-file --
        // which is what a console with nothing typed into it gives.
        const int std_stream = imp.symbol == "__ZSt4cout"   ? 0
                               : imp.symbol == "__ZSt4cerr" ? 1
                               : imp.symbol == "__ZSt4clog" ? 2
                               : imp.symbol == "__ZSt3cin"  ? 3
                                                            : -1;
        if (std_stream >= 0) size = LibcBridge::kGuestStreamCell;
        // And libc++'s: a basic_ostream of that library's shape -- a vptr and
        // basic_ios four bytes in -- over a streambuf whose characters go to
        // the same log. See LibcBridge::layOutLibcxxStandardStream.
        const int cxx_stream = imp.symbol == "__ZNSt3__14coutE"   ? 0
                               : imp.symbol == "__ZNSt3__14cerrE" ? 1
                               : imp.symbol == "__ZNSt3__15wcoutE" ? 2
                               : imp.symbol == "__ZNSt3__14clogE" ? 3
                               : imp.symbol == "__ZNSt3__13cinE" ? 4
                                                                 : -1;
        if (cxx_stream >= 0) size = LibcBridge::kGuestStreamCell;
        // libstdc++'s wide four, laid out the same way over wide streams;
        // two apps log to std::wclog.
        const int wide_stream = imp.symbol == "__ZSt5wcout"   ? 0
                                : imp.symbol == "__ZSt5wcerr" ? 1
                                : imp.symbol == "__ZSt5wclog" ? 2
                                : imp.symbol == "__ZSt4wcin"  ? 3
                                                              : -1;
        if (wide_stream >= 0) size = LibcBridge::kGuestWideStreamCell;
        // std::nothrow, the tag that picks the non-throwing operator new. An
        // empty struct, so its only content is its address; a word rather than
        // the one byte it really is, because the cell is never read and an
        // aligned one is cheaper to hand out than a byte in the middle of
        // another.
        if (imp.symbol == "__ZSt7nothrow") size = 4;
        // The C++ ABI's type_info classes, which are vtables and so are data.
        // A guest with RTTI carries a type_info object per type and each one's
        // first word is this symbol plus eight -- the vptr, written by a static
        // initialiser before main runs. Left unbound that initialiser reads an
        // import trap, and reading a trap is a fault. Three of the staged apps
        // import at least two of the three class kinds.
        //
        // The other two kinds are here for the same reason and not because
        // anything reads them differently. A `catch (Foo*)` gives the catch a
        // type_info of pointer kind and `catch (SomeEnum)` one of enum kind,
        // and the compiler emits the type_info whether or not the catch is
        // ever reached: one staged app imports both, two more the pointer one.
        // Their static initialisers fault on an unbound vtable exactly as the
        // class ones do.
        //
        // Forty-four bytes because that is what libstdc++'s are: two words of
        // header and nine virtual functions, measured between
        // __ZTVN10__cxxabiv117__class_type_infoE and
        // __ZTVN10__cxxabiv120__si_class_type_infoE in an app that carries its
        // own copies rather than importing them. The slots stay zero, and that
        // is the useful half: what reads one of these is RTTI comparing two
        // vptrs for identity, which two type_infos of the same kind pass
        // because they hold the same address, and a call through a slot is a
        // branch to zero that the guest fault handler names. A
        // plausible-looking address would be a branch into whatever happened to
        // be there.
        //
        // The pointer and enum kinds get the same forty-four, which is not a
        // measurement of theirs -- __pbase_type_info adds a slot or two over
        // __class_type_info. It does not have to be one: the size is only how
        // much zeroed memory sits behind the vptr, and the guest never calls
        // through these at all. __do_catch and __do_upcast, the slots that
        // would run off the end of a short table, are the unwinder's and the
        // unwinder is this side -- see sjljPersonality, which reads the RTTI
        // graph itself rather than calling into the guest's copy of it.
        // The function, array and pointer-to-member kinds as well: a
        // `catch (void (*)())` and a type_info of a member pointer are
        // records like the others, and their vptrs are compared the same way.
        bool cxxabi_vtable =
            imp.symbol == "__ZTVN10__cxxabiv116__enum_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv117__array_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv120__function_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv129__pointer_to_member_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv117__class_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv119__pointer_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv120__si_class_type_infoE" ||
            imp.symbol == "__ZTVN10__cxxabiv121__vmi_class_type_infoE";
        if (cxxabi_vtable) size = 44;
        // `@catch (NSException *)`, and every other catch of a framework
        // class. What the exception table names is not the class: it is the
        // class's `_OBJC_EHTYPE_$_` record, so an unbound one leaves the
        // personality routine holding an import trap where a record should be
        // and a catch it can only refuse. The record for a class of the guest's
        // own is defined in its own image and wants nothing here.
        //
        // Three words, of which only the class is filled in. The vtable is
        // libobjc's, and nothing calls through it -- the personality routine
        // that reads one of these is this side's own, and it reads the class
        // directly; the name is libobjc's mangling of the class name and
        // nothing asks for it.
        const char* ehtype_class = nullptr;
        if (imp.symbol.compare(0, 15, "_OBJC_EHTYPE_$_") == 0 &&
            imp.symbol.size() > 15) {
            ehtype_class = imp.symbol.c_str() + 15;
        }
        if (ehtype_class) size = kObjcEhTypeSize;
        // The other half of the same record, for an app that defines its own.
        //
        // A guest that writes `@catch (MyError *e)` emits an
        // _OBJC_EHTYPE_$_MyError of its own, and that record's first word is
        // libobjc's objc_ehtype_vtable -- so the image imports the vtable even
        // though the record is its own. Three of the staged apps do; it is the
        // most-shared gap the census had left.
        //
        // Three zero words, and the zeros are the point. Nothing on this side
        // reads through this: the personality routine that meets one of these
        // records is this side's own and it reads the class at offset 8 -- see
        // catchClassFor. What the binding is for is that the word be an
        // address at all, because the alternative is an import trap sitting
        // where a vtable pointer belongs, and a guest that copies its own
        // record around would carry the trap with it.
        const bool ehtype_vtable = imp.symbol == "_objc_ehtype_vtable";
        if (ehtype_vtable) size = kObjcEhTypeSize;
        // The three standard streams, which are FILE** and not FILE*: the guest
        // loads the pointer out of the variable and passes it straight on, so
        // an unbound one faults on the load rather than on the use. The staged
        // apps read __stdinp and __stderrp; the third goes in beside them
        // because a guest that has stdio has all three.
        //
        // What goes in the cell is a handle out of the libc bridge's file
        // table, not a pointer to anything: a host FILE* does not fit in a
        // guest word, which is why every file the guest holds is a handle
        // already. See LibcBridge::kStdinHandle for why the three have fixed
        // slots.
        uint32_t stream_handle = 0;
        if (imp.symbol == "___stdinp") stream_handle = LibcBridge::kStdinHandle;
        if (imp.symbol == "___stdoutp") stream_handle = LibcBridge::kStdoutHandle;
        if (imp.symbol == "___stderrp") stream_handle = LibcBridge::kStderrHandle;
        if (stream_handle) size = 4;
        // The only one of these that is not zeros. Left unbound it would read
        // as the all-zero matrix, which is not a harmless wrong answer -- it
        // is the transform that collapses everything it is applied to.
        bool identity = imp.symbol == "_CGAffineTransformIdentity";
        if (zero_struct) size = 8;
        if (zero_rect) size = 16;   // four guest floats
        if (zero_fenv) size = 16;   // the FPSCR and three reserved words
        if (identity) size = 24;    // six guest floats
        if (word) size = 4;
        if (dbl) size = 8;
        if (named_double) size = 8;
        // Last, so that a symbol something above answered exactly is never
        // answered again by inspection -- and never for a name the C++ runtime
        // records below own, because the host really does export a
        // _ZTISt9exception of its own and it is not one the guest can hold.
        if (!size && !cxxRuntimeOwns(imp.symbol)) {
            named = byInspection(imp.symbol);
            if (named) size = 4;
        }
        if (!size) continue;

        uint32_t addr = allocGuest(size);
        if (!addr) continue;
        memset(memory_.host(addr), 0, size);
        for (const auto& e : kStrings) {
            if (imp.symbol == e.symbol) {
                memory_.write<uint32_t>(addr, handleFor((void*)e.get()));
            }
        }
        if (named) memory_.write<uint32_t>(addr, handleFor((void*)named));
        if (ehtype_class) {
            // A class the host does not have is left as three zero words,
            // which catchClassFor answers null for -- a catch this side
            // cannot decide, said once and honestly, rather than a class
            // picked because it was nearby.
            if (Class c = objc_getClass(ehtype_class)) {
                memory_.write<uint32_t>(addr + kObjcEhTypeClass,
                                     handleFor((void*)c));
            }
        }
        if (dbl) {
            double v = 978307200.0;  // seconds between 1970 and the CF epoch
            memcpy(memory_.host(addr), &v, 8);
        }
        if (named_double) memcpy(memory_.host(addr), named_double, 8);
        if (rune_locale) fillGuestRuneLocale(addr);
        if (cf_callbacks) callback_records.emplace_back(addr, imp.symbol);
        if (environ_array) {
            // The guest's, copied. Nothing is shared: a guest that writes over
            // one of these strings writes over its own copy, which is the same
            // separation getenv keeps. Null-terminated, because that is the
            // only thing that says where the array ends.
            //
            // Built from guestEnvironment rather than from this process's own
            // environ, which is what it used to walk -- that handed the person
            // running the emulator, their home directory and the emulator's
            // own switches to any guest that read the symbol. Two of the staged
            // apps read it.
            std::vector<uint32_t> entries;
            for (const auto& [name, value] : guestEnvironment()) {
                const std::string line = name + "=" + value;
                const size_t n = line.size();
                const uint32_t at = allocGuest(n + 1);
                if (!at) break;
                memcpy(memory_.host(at), line.c_str(), n + 1);
                entries.push_back(at);
            }
            const uint32_t arr =
                allocGuest((entries.size() + 1) * 4);
            if (arr) {
                for (size_t i = 0; i < entries.size(); ++i) {
                    memory_.write<uint32_t>(arr + static_cast<uint32_t>(i) * 4,
                                         entries[i]);
                }
                memory_.write<uint32_t>(
                    arr + static_cast<uint32_t>(entries.size()) * 4, 0);
                memory_.write<uint32_t>(addr, arr);
            }
        }
        if (tz_names || tz_offset || tz_daylight) {
            LibcBridge::ZoneCells& zc = libc_.zone_cells_;
            (tz_names ? zc.tzname : tz_offset ? zc.timezone : zc.daylight).push_back(addr);
            libc_.writeZoneCells();
        }
        if (bootstrap) memory_.write<uint32_t>(addr, 0x707);
        if (errno_count) memory_.write<uint32_t>(addr, static_cast<uint32_t>(sys_nerr));
        if (getopt_cell) {
            LibcBridge::OptCells& oc = libc_.opt_cells_;
            if (imp.symbol == "_optind") { oc.optind = addr; memory_.write<uint32_t>(addr, 1); }
            if (imp.symbol == "_opterr") { oc.opterr = addr; memory_.write<uint32_t>(addr, 1); }
            if (imp.symbol == "_optopt") oc.optopt = addr;
            if (imp.symbol == "_optarg") oc.optarg = addr;
            if (imp.symbol == "_optreset") oc.optreset = addr;
        }
        if (map_null || map_world || map_size) {
            constexpr double kWorld = 268435456.0;
            const double v[4] = {map_null ? INFINITY : map_world ? 0.0 : kWorld,
                                 map_null ? INFINITY : map_world ? 0.0 : kWorld,
                                 map_world ? kWorld : 0.0, map_world ? kWorld : 0.0};
            memcpy(memory_.host(addr), v, size);
        }
        if (os_log_default) memcpy(memory_.host(addr), "default", 8);
        if (errlist) {
            for (int i = 0; i < sys_nerr; ++i)
                memory_.write<uint32_t>(addr + static_cast<uint32_t>(i) * 4, guestCString(strerror(i)));
        }
        if (dh_group) memory_.write<uint32_t>(addr, opaqueHandle(LibcBridge::dhGroupToken()));
        if (trail_bytes) {
            for (uint32_t b = 0; b < 256; ++b)
                memory_.write<uint8_t>(addr + b, b < 0xC0 ? 0 : b < 0xE0 ? 1 : b < 0xF0 ? 2 : b < 0xF8 ? 3
                                              : b < 0xFC ? 4 : b < 0xFE ? 5 : 0);
        }
        if (mb_cur_max) memory_.write<uint32_t>(addr, 1);
        if (signal_names) {
            for (int i = 0; i < NSIG; ++i) {
                const char* text = imp.symbol == "_sys_signame" ? sys_signame[i] : sys_siglist[i];
                memory_.write<uint32_t>(addr + static_cast<uint32_t>(i) * 4,
                                     text ? guestCString(text) : 0);
            }
        }
        if (identity) {
            const float m[6] = {1, 0, 0, 1, 0, 0};
            memcpy(memory_.host(addr), m, sizeof m);
        }
        // libstdc++'s own arithmetic, which the guest compares its lengths
        // against before deciding a string is too long to build.
        if (max_size) memory_.write<uint32_t>(addr, ((0xFFFFFFFFu - 12) - 1) / 4);
        // The same arithmetic in characters of four bytes:
        // (((npos - sizeof(_Rep_base)) / sizeof(wchar_t)) - 1) / 4.
        if (wide_max_size) memory_.write<uint32_t>(addr, ((0xFFFFFFFFu - 12) / 4 - 1) / 4);
        if (has_string_constant) memory_.write<uint32_t>(addr, string_constant);
        if (cf_allocator) memory_.write<uint32_t>(addr, allocator_word);
        if (address_book_property && systemMayAsk(@"NSContactsUsageDescription")) {
            static void* const book =
                dlopen("/System/Library/Frameworks/AddressBook.framework/AddressBook", RTLD_LAZY);
            if (const void* real = book ? dlsym(book, imp.symbol.c_str() + 1) : nullptr)
                memory_.write<int32_t>(addr, *static_cast<const int32_t*>(real));
        }
        if (cxx_stream >= 0) streams.push_back({addr, cxx_stream, false});
        if (wide_stream >= 0) streams.push_back({addr, wide_stream, true});
        if (std_stream >= 0) {
            // Sixteen bytes: three words in front of the vptr and the vptr.
            if (const uint32_t vt = allocGuest(16)) {
                libc_.layOutStandardStream(addr, vt, std_stream);
            }
        }
        if (stream_handle) memory_.write<uint32_t>(addr, stream_handle);
        // Remembered as well as bound. Every stack block the guest builds
        // writes this cell's address into its own first word, which is the only
        // mark that separates a block from any other pointer it hands over --
        // and a block handed where an object is expected has to be recognised
        // before anything tries to message it.
        if (imp.symbol == "__NSConcreteStackBlock") stack_block_isa_ = addr;
        if (imp.symbol == "__NSConcreteGlobalBlock") global_block_isa_ = addr;
        if (mach_task) memory_.write<uint32_t>(addr, mach_task_self());
        if (page_size) {
            const bool size = imp.symbol == "_vm_page_size" ||
                              imp.symbol == "_vm_kernel_page_size";
            const bool mask = imp.symbol == "_vm_page_mask" ||
                              imp.symbol == "_vm_kernel_page_mask";
            memory_.write<uint32_t>(addr, size ? 4096u : mask ? 4095u : 12u);
        }
        // dispatch_get_main_queue() is not a call: it is the address of this
        // variable, so this bind is where the main queue gets its identity.
        if (imp.symbol == "__dispatch_main_q") noteDispatchVariable(imp.symbol, addr);
        // ...and the same for the source types, which is where each of them
        // gets the identity dispatch_source_create compares against. Kept by
        // address rather than in a field apiece, so that a refusal can say
        // which type it was handed however many of them the guest imported.
        if (dispatch_token) noteDispatchVariable(imp.symbol, addr);
        // Plus each site's addend, which is what makes a type_info's vptr
        // land on `__ZTVN10__cxxabiv1..E + 8` rather than eight bytes short of
        // it. Short of it, rttiKind matches none of the three kinds,
        // findSubobject follows no base, and every dynamic_cast that is not
        // the identity answers null.
        for (size_t i = 0; i < imp.sites.size(); ++i)
            memory_.write<uint32_t>(imp.sites[i], addr + imp.addend(i));
        ++bound;
    }
    // The C++ runtime records, after the loop rather than inside it: each one
    // holds the address of a __cxxabiv1 vtable, and those are bound by the
    // loop above. (std::wcout and libc++'s std::cout had them built inside it,
    // where their import came before the vtables': no catch could read a
    // record then, not one of std::exception& either.) Built once and shared -- a class's type_info and its vtable
    // are named from several sites and from LibcBridge as well, and two copies
    // of either would be two types.
    //
    // The addend is what puts a vtable reference eight bytes in, on the vptr
    // rather than on the offset-to-top, exactly as it does for the type_info
    // vtables a few lines up.
    //
    // Which imports want one is gathered before anything is built, because
    // building mints a trap for each vtable slot and that appends to the
    // loader's import table -- so the walk that finds them has to be over by
    // then. The pointers stay good across the appends: the table is reserved
    // at load for exactly this, and never reallocates.
    if (!asked) layOutFrameworkIvars();
    for (const auto& [record, name] : callback_records) {
        const bool hashed = name != "_kCFTypeArrayCallBacks" &&
                            name != "_kCFTypeDictionaryValueCallBacks";
        const bool copies = name == "_kCFCopyStringDictionaryKeyCallBacks" ||
                            name == "_kCFCopyStringSetCallBacks" || name == "_kCFCopyStringBagCallBacks";
        fillStandardContainerCallbacks(record, hashed, copies);
    }
    std::vector<const Import*> cxx_imports;
    for (const Import& imp : walked) {
        if (!imp.sites.empty() && cxxRuntimeOwns(imp.symbol)) cxx_imports.push_back(&imp);
    }
    for (const Import* imp : cxx_imports) {
        uint32_t addr = cxxRuntimeSymbol(imp->symbol);
        // The iostreams half of the same table. Asked second, and only for a
        // name cxxRuntimeSymbol did not have, so the exception hierarchy stays
        // the one that answers first for anything both could claim.
        if (!addr) addr = libc_.iostreamTable(imp->symbol, loader_, *this);
        if (!addr) continue;
        for (size_t i = 0; i < imp->sites.size(); ++i)
            memory_.write<uint32_t>(imp->sites[i], addr + imp->addend(i));
        ++bound;
    }
    for (const Stream& stream : streams) {
        if (stream.wide) libc_.layOutWideStandardStream(stream.addr, stream.which, loader_, *this);
        else libc_.layOutLibcxxStandardStream(stream.addr, stream.which, loader_, *this);
    }
    if (asked) return bound;
    // Every C++ vtable and VTT this side did not supply, poisoned rather than
    // left at zero.
    //
    // A vtable is a data symbol, so an unbound one reads back as zero -- and
    // zero is a value the guest does arithmetic on before it ever dispatches
    // through it. A class with a virtual base takes the base's offset out of
    // the three words in front of the table, so the first thing the
    // constructor does is read address 0 - 12: a fault `touching 0xfffffff4`,
    // with the vtable in r2 and nothing else to say so.
    //
    // The refusal the iostreams family was left with was meant to stop a
    // guest "with the name of the entry point it wanted". That works for a
    // function, whose unbound import is a trap that reports its own name. It
    // has never worked for a vtable. So an unprovided one gets a small table
    // whose every word is that symbol's own trap: reading the offset in front
    // of it answers zero rather than faulting, and the first call through it
    // arrives at a trap that names the vtable it came from.
    //
    // Not a fix for anything -- the guest still stops. It is the difference
    // between stopping with a name and dereferencing null twelve bytes below
    // the bottom of the address space, which is where an evening went.
    std::vector<const Import*> empty_tables;
    for (const Import& imp : loader_.imports()) {
        if (imp.sites.empty()) continue;
        if (imp.symbol.compare(0, 5, "__ZTV") != 0 &&
            imp.symbol.compare(0, 5, "__ZTT") != 0) {
            continue;
        }
        // Only the ones nothing above answered. A slot that still holds what
        // the image was linked with is one no bind reached.
        if (memory_.read<uint32_t>(imp.sites.front()) != 0) continue;
        empty_tables.push_back(&imp);
    }
    for (const Import* imp : empty_tables) {
        const uint32_t trap = loader_.trapForSymbol(imp->symbol);
        if (!trap) continue;
        // Sixteen words is the whole of libstdc++'s streambuf table and more
        // than any of these needs; the three in front are what a virtual base
        // is found through.
        constexpr uint32_t kWords = 20;
        const uint32_t table = allocGuest(kWords * 4);
        if (!table) continue;
        for (uint32_t i = 0; i < kWords; ++i) {
            // Zero in front of the address point, traps behind it: an offset
            // read from there is a plain zero rather than a fault, and every
            // slot a call could go through names this symbol.
            memory_.write<uint32_t>(table + i * 4, i < 3 ? 0u : trap);
        }
        const uint32_t point = table + 12;
        for (size_t i = 0; i < imp->sites.size(); ++i) {
            memory_.write<uint32_t>(imp->sites[i], point + imp->addend(i));
        }
        NSLog(@"ios32: the guest imports %s, which this side does not provide; "
              @"a call through it will stop with that name",
              imp->symbol.c_str());
    }

    // And every C++ variable still unanswered, by name. A function nothing
    // answers stops the guest at its trap with the name on it; a variable
    // stops nothing. The guest loads the trap's address and reads through
    // it, the trap page reads as zero, and whatever the library defined the
    // variable as -- a -1, a table, a facet's id -- the guest goes on with a
    // zero and nothing says so. This is what says so.
    for (const std::string& symbol : unansweredCxxVariables()) {
        NSLog(@"ios32: the guest imports the variable %s (%s), which this side does "
              @"not provide; it reads as 0 whatever the library defined it as",
              cxxVariableName(symbol).c_str(), symbol.c_str());
    }

    if (inspected) {
        static mach_timebase_info_data_t tb = [] {
            mach_timebase_info_data_t v;
            mach_timebase_info(&v);
            return v;
        }();
        NSLog(@"ios32: boot: %llu symbols asked of dlsym, %.0f ms in it",
              (unsigned long long)inspected,
              (double)inspect_nanos * tb.numer / tb.denom / 1e6);
    }
    return bound;
}
