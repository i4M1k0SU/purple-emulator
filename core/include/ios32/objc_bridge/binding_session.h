// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: construction, binding, the guest's bundle and paths, the session's end, and its windows.
    ObjCBridge(GuestMemory& memory, const Loader& loader);
    ~ObjCBridge();

    // The bridge this process is running a guest through, or null between
    // guests. The substituted classes are plain Objective-C -- their IMPs have
    // no room to carry a bridge pointer -- so this is how one is found; see
    // g_bridge in the .mm, which is what it answers and which the constructor
    // and the teardown keep.
    static ObjCBridge* live();

    // While the launcher hands a guest window its root controller. UIKit's
    // -setRootViewController: takes every controller's view out of the window
    // and the launcher puts them straight back, so the guest's controllers are
    // told -viewWillDisappear: and -viewDidDisappear: about a disappearance a
    // phone never made -- and an app of 2010 can stop its game there: one
    // that invalidates its display link in -viewWillDisappear: has its title
    // screen stand after three frames. Those two callbacks are not passed on
    // while this is set; see trampolineCall.
    void setQuietDisappearance(bool on) {
        quiet_disappearance_.store(on, std::memory_order_relaxed);
    }
    bool quietDisappearance() const {
        return quiet_disappearance_.load(std::memory_order_relaxed);
    }
    std::atomic<bool> quiet_disappearance_{false};

    // A @dynamic property a guest category declares on a layer class gets
    // accessors kept as an associated object; see the definition for why
    // CALayer's own do not arrive. `letters`/`values` are the attribute
    // string taken apart.
    void addLayerDynamicAccessors(void* cls, const std::string& name,
                                  const std::vector<std::string>& letters,
                                  const std::vector<std::string>& values);

    // Publishes the main context as standing still, and takes that back. Used
    // by MainParked in objc_bridge.mm, which is the only caller; public
    // because that guard is a file-scope class rather than a member.
    void holdMainStill(Interpreter& interpreter, bool still);

    // Which guest context is running: the identity _pthread_self answers with,
    // which is the main context's or a guest thread's. Public because the GL
    // state needs it -- +[EAGLContext setCurrentContext:] is a choice the
    // *guest's* thread makes, and a guest thread is carried by whatever host
    // thread the pump or a queue hands it. See metal_gl.mm.
    uint32_t guestContextId() const { return contextId(); }

    // Replaces the import traps planted for _OBJC_CLASS_$_* with real object
    // tokens, so a guest class reference is a working receiver from the start.
    // Returns how many were resolved; unresolved ones keep their trap.
    int bindClasses();

    // A library a bind names, brought into this process because the guest
    // expects it to be there and the launcher does not link it. `leaf` is the
    // install name's last component, as the bind records it, and `wanted` is
    // whatever asked -- a class name or a symbol -- and appears in the log if
    // no path can be built that loads. Both halves of a bind reach this: a
    // class the runtime has never heard of, and a data symbol dlsym cannot
    // find. Tried once per library, whatever the answer was.
    bool loadImportLibrary(const std::string& leaf, const char* wanted);

    // Imported *data* symbols. These cannot be traps: the guest dereferences
    // them rather than calling them, and several have a different layout on
    // each side -- CGRectZero is four floats in the guest and four doubles
    // natively. Each gets a small guest allocation holding the guest-shaped
    // value, and the bind sites point at that.
    // Every import's, or the one `asked` says.
    int bindDataSymbols(const Import* asked = nullptr);
    uint32_t variableNamed(const std::string& name);

    // A static constant of basic_string's that has an address, by the name a
    // guest imports it under, and the value armv7's libstdc++.6.dylib and
    // libc++.1.dylib gave it. False for any other name. See the definition
    // for which, and for why a guest imports one at all.
    static bool basicStringConstant(const std::string& symbol, uint32_t* value);
    // One of CoreFoundation's allocator constants, by the name a guest
    // imports it under, and the word its variable holds: null for the default
    // one, a handle for each that is an object, and the device's own number
    // for the one that is neither. False for any other name. See the
    // definition for why they are told apart, and for the switch.
    bool allocatorConstant(const std::string& symbol, uint32_t* word);
    // Whether a guest's word names kCFAllocatorNull, the allocator that
    // allocates nothing and frees nothing.
    bool isNullAllocator(uint32_t word) const;
    // Whether a hand-written bridge answers this name by making an object
    // with the allocator in its first argument. See the definition.
    static bool makesWithAllocator(const char* symbol);
    // Said once per symbol: a creation asked for with kCFAllocatorNull was
    // answered as a device answers it, with nothing.
    void noteNullAllocator(const char* symbol);
    // Says, a few times, that an empty array of policies was given on to
    // SecTrustCreateWithCertificates as none. See gen::Frame::emptyPolicies.
    void noteEmptyPolicies();
    // What a C++ name says it is, demangled, where it names a variable: a
    // static member, a namespace's object, a table. Empty for a function,
    // and for a name that is not a C++ one. Spelled as the guest imports it,
    // leading underscore and all.
    static std::string cxxVariableName(const std::string& symbol);
    // The C++ variables the guest imports that still read as their import
    // trap: nothing on this side answered them, and a trap reads as zero.
    // bindDataSymbols says each of them once it has bound what it can.
    std::vector<std::string> unansweredCxxVariables() const;

    // One guest CFRunLoopSourceContext, kept alive for as long as the source
    // is. The host context's `info` points at one of these, so the callbacks
    // it carries can find the bridge and the guest's own function pointers
    // again; a std::list because the addresses have to stay put and the list
    // is only ever appended to. The context's retain and release are the
    // guest's, called when CoreFoundation calls them; see guest_info_hold.h.
    struct GuestRunLoopSource {
        ObjCBridge* bridge;
        uint32_t info;
        uint32_t perform;
        uint32_t schedule;
        uint32_t cancel;
        GuestInfoHold hold;
        // What CoreFoundation is given as the source's perform: the guest's,
        // entered with its info. A function of its own name, because that
        // name is what tells a source made this way from every other; see
        // isGuestsOwnRunLoopSource.
        static void performGuest(void* record);
    };
    std::list<GuestRunLoopSource> run_loop_sources_;
    // Whether `obj` is a run loop source CFRunLoopSourceCreate made for the
    // guest, with callbacks of its own: one whose perform is
    // GuestRunLoopSource::performGuest. See ledgerIsWholeFor for why it is
    // asked.
    static bool isGuestsOwnRunLoopSource(const void* obj);
    // A CoreFoundation timer's, observer's or file descriptor's callout, which
    // is a guest function, the info the guest gave with it and its context's
    // retain and release (see guest_info_hold.h); and the objects made with
    // one, invalidated when the session ends. `object` is the one the record
    // was made for, so that a timer's context can be answered once
    // CoreFoundation has taken its info away.
    struct GuestCallout {
        ObjCBridge* bridge = nullptr;
        uint32_t fn = 0;
        uint32_t info = 0;
        GuestInfoHold hold;
        const void* object = nullptr;
        // CoreFoundation's holds on the record: the object's own, and one
        // around each callout in flight. See countGuestInfoHold.
        std::atomic<int> cf_holds{0};
    };
    std::list<GuestCallout> cf_callouts_;
    // By address and not held: one the guest has let go of, and its run loop
    // with it, is gone before the session is, and forgetHandle takes it off.
    // Under handles_mutex_.
    std::unordered_set<const void*> cf_callout_objects_;  // CFTypeRef
    // A guest context's retain or release (`what`, for the log), entered with
    // the info as every callout of these objects is entered: through
    // callGuestPointer, on the thread that asks, which holds no lock of
    // CoreFoundation's (see guest_info_hold.h). False,
    // and nothing written to `answer`, for a null function or a call the
    // guest's turn was refused for -- said, unless the session is over. See
    // guest_info_hold.h.
    bool callGuestInfoFunction(uint32_t fn, uint32_t info, const char* what, uint32_t* answer);

    // The same arrangement for a Darwin notification observer: the record is
    // what CoreFoundation is given as the observer pointer, so the callback
    // can find the guest's own function and the guest's own observer token
    // again. Removing looks the record up by the guest's token, which is what
    // the guest passes back.
    struct GuestNotificationObserver {
        ObjCBridge* bridge;
        uint32_t observer;
        uint32_t callback;
    };
    std::list<GuestNotificationObserver> notification_observers_;

    // A binary heap's comparator, which is the guest's. The heap's members are
    // the guest's own words -- whatever it added -- and nothing but this
    // function ever looks inside one, so they travel as themselves rather than
    // as host pointers.
    struct GuestHeapCompare {
        ObjCBridge* bridge;
        uint32_t compare;
        uint32_t info;
    };
    std::list<GuestHeapCompare> heap_comparators_;

    // One framework constant whose difficulty is its *width* rather than its
    // value -- a CGFloat, a struct of them, or an integer that is eight bytes
    // here and four there -- written where the guest can read it. The symbol
    // is spelled as the guest imports it, leading underscore and all, and the
    // answer is the guest address the value went to, or zero if the name is
    // not one of them or this host does not export it.
    //
    // `host` says where to read the value from and defaults to asking this
    // process. m32run's --dataconst passes one in, because the harness runs on
    // a Mac: CoreGraphics and Foundation are there, UIKit is not there at all,
    // and UIKit's are the numbers most worth checking.
    // What a libdispatch variable at `addr` stands for: a source type, the
    // empty data object, a data destructor. bindDataSymbols says it for every
    // one the guest imports; public so that m32run can say it for one the
    // image it was given does not.
    void noteDispatchVariable(const std::string& symbol, uint32_t addr);
    uint32_t bindSizedConstant(const std::string& symbol,
                               const void* host = nullptr);
    // The bytes bindSizedConstant writes, as this host lays them out, for a
    // constant it never reads from the host -- one no header declares, written
    // into its table -- and nothing for any other name. m32run's
    // --written-constants prints them.
    static std::string writtenSizedConstant(const std::string& symbol);

    // The guest address of one of the C++ runtime objects this side supplies:
    // a type_info for a standard exception class or a fundamental type, or the
    // vtable one of those exception classes dispatches through. Zero for a
    // name this side does not build, and zero if the guest heap had no room.
    //
    // Built on the first ask and never again, because the addresses are what
    // the guest keeps: a type_info is compared by identity and a vptr is
    // stored in every object of its class, so a second copy of either would be
    // a second type as far as the guest's own RTTI is concerned.
    //
    // Wanted in two places, which is why it is here rather than inside
    // bindDataSymbols: the bind writes these addresses into the guest's import
    // slots, and the exception constructors in LibcBridge write the vtable's
    // into every object they build -- including for a class whose vtable the
    // guest never imported, because the library's own constructor is where
    // that store happens and the library is this side.
    uint32_t cxxRuntimeSymbol(const std::string& name);

    // Constant NSStrings that the compiler laid out inside the image itself.
    // The guest passes their addresses around as ordinary objects, so each one
    // needs a native counterpart that objectFor() can find.
    // `slide` is where the image was loaded, which is zero for the app's own
    // and kLibraryBase-and-up for everything beside it. Every loaded image
    // needs this, not only the executable: a library's @"..." is a
    // __builtin_CFString in its own __cfstring exactly as the app's is, and
    // one that is never turned into an NSString is an object that answers no
    // selector at all.
    int bindConstantStrings(const Image& img, uint32_t slide = 0);
    // One of them: the sixteen bytes at `addr`. False for a record that is
    // not one this side can read. A constant that names the device's media
    // directory is made with this guest's own in its place; see
    // guestDeviceMediaPath in libc_bridge.h.
    bool bindConstantString(uint32_t addr);
    // Whether a constant string is held as a constant string record (the
    // default) or made as any other string is (IOS32_LITERAL_RECORDS=0). See
    // hostConstantString.
    static bool literalRecordsWanted();

    // Point every selector reference in an image at one address per name, the
    // way libobjc uniques the selectors it hands out. Answers how many cells
    // were re-aimed. The app's own image has to go first: whichever image is
    // seen first defines the address the rest are pointed at.
    int uniqueSelectors(const Image& img, uint32_t slide = 0);

    // Creates a real native class for every class the guest defines, so that
    // UIKit and Foundation can see them by name and message them. Guest ivars
    // are appended after the native superclass's, and the guest's ivar offset
    // globals are rewritten with what the native runtime decided -- non-fragile
    // ivars are what make that legal.
    //
    // The classes belong to the app rather than to the session. They cannot be
    // disposed while instances of them are alive, and a stopped guest leaves
    // instances alive, so a relaunch is given the same ones with their guest
    // methods re-aimed at this bridge -- a second set would leave the runtime
    // with two classes of the same name, and a nib would find the wrong one.
    int registerGuestClasses(const Image& img);

    // Native Class for a guest class_t address, or nil.
    void* classForGuestAddress(uint32_t addr) const;
    // The class an instance's own first word names, where the guest has read
    // that word itself, or null. See the definition.
    void* classAnIsaWordNames(uint32_t word) const;
    // The class a guest `@catch (Foo *)` names, out of whatever its exception
    // table points at, or null. See the definition for the three shapes.
    void* catchClassFor(uint32_t at) const;
    // The Class this session registered for a guest class name, or null.
    void* classForGuestName(const std::string& name) const;
    // What this app's synthesised classes are registered under, ending in an
    // underscore. Derived from the app rather than from launch order, because
    // the name reaches save files -- see materialiseClass. The session's from
    // its start: set with the bundle path, never on first asking. See
    // classPrefixFor.
    const std::string& classPrefix() const;
    // The prefix an app staged at `bundle_path` has its classes registered
    // under; `ios32_` alone for a host that names no bundle.
    static std::string classPrefixFor(const std::string& bundle_path);
    // Whether a registered class name is one of this app's: one made under
    // classPrefix(). False for a framework's class and another app's.
    bool isThisAppsClassName(const char* name) const;
    // Whether this app is told its own protocol lists. Cached per session,
    // because it is asked once per guest class registered.
    bool guestProtocolsWanted() const;
    mutable int guest_protocols_ = -1;

    // What imp_implementationWithBlock handed out, and the guest block
    // behind each one. Small and permanent: a swizzle installs its IMP
    // once and the class keeps it for the session.
    std::map<uint32_t, uint32_t> imp_blocks_;

    // The guest's own NSBundle, made on first use. Answered to the guest as
    // +[NSBundle mainBundle], and to UIKit as the bundle a guest view
    // controller's nib comes out of.
    void* guestBundle();
    // The guest bundle's Info.plist as the guest's own device read it: an
    // NSDictionary with the keys written for one platform or one device --
    // `key-iphoneos`, `key~ipad` -- folded into the plain key for an iPad when
    // the guest is told it is one and for a phone otherwise, and the suffixed
    // keys gone. The bundle's own answer is folded for the device this
    // process is on, which is a phone whatever the guest is. One dictionary
    // for the session; -[NSBundle infoDictionary] and CFBundleGetInfoDictionary
    // on the guest's bundle are answered with it. Null with no guest bundle.
    // Mutable, as a device's was: what a guest writes into it is what every
    // one of those routes answers afterwards.
    void* guestInfoDictionary();
    // One key of it, an NSString, as -objectForInfoDictionaryKey: and
    // CFBundleGetValueForInfoDictionaryKey answer: the guest's localised
    // InfoPlist.strings first, then the dictionary above.
    void* guestInfoValue(void* key);
    // The options a store an old Core Data wrote is opened with, or null when
    // the open needs nothing; may migrate the store in place. Public for
    // m32run --coredata. See the definition.
    void* seedStoreOptions(void* coordinator, void* type, void* configuration, void* url,
                           void* options);
    // The same bundle as a CFBundleRef, which is not the same object: NSBundle
    // and CFBundle are not toll-free bridged, so a guest that asks
    // CFBundleGetMainBundle() cannot be handed the one above. Made on first
    // use from the same path and kept for the session, because the function it
    // answers is a Get: the caller does not own what it is given.
    //
    // Seven of the staged apps call CFBundleGetMainBundle, and until this
    // existed every one of them was handed the *launcher's* bundle -- so
    // CFBundleGetIdentifier said jp.i4m1k0su.ios32 and
    // CFBundleGetValueForInfoDictionaryKey answered out of the launcher's
    // Info.plist. +[NSBundle mainBundle] has been the guest's for a long time;
    // this is its CoreFoundation twin, which was missed.
    void* guestCFBundle();
    // The guest's preferences, for the CFPreferences shims in cg_bridge.mm.
    // The first is the defaults object every NSUserDefaults message already
    // goes through -- the App family is documented as the same store, so it
    // has to be the same object -- or null when this guest has no store of its
    // own (the macOS harness, or a container that could not be made). The
    // second answers whether an applicationID names that store, and the third
    // is the identifier it is filed under.
    void* guestDefaults();
    bool guestPrefsDomain(void* application_id);
    void* guestPrefsIdentifier();
    // The guest's container root, empty when it has none (the macOS harness,
    // or links that could not be made). The C bridges answer HOME and the
    // passwd entry out of this, so that a guest asking in C is told the same
    // directory NSHomeDirectory already answers it in Objective-C.
    const std::string& guestHome() const { return guest_home_; }
    // The environment an app of this era finds itself in, which is not this
    // process's own. Built rather than cached: the container it names is
    // settled during session setup and the first guest to ask may ask before
    // that. See the definition for what is in it and why nothing else is.
    std::vector<std::pair<std::string, std::string>> guestEnvironment();
    // A host path inside the launcher's container, said as the guest's own;
    // anything outside it comes back unchanged. -guestContainerPath is the
    // same rewrite in Objective-C, for the callers that already hold an
    // NSString.
    std::string guestPathFor(const std::string& host_path);
    // A fully resolved path -- one that has followed the links the guest's
    // home is made of, as realpath's answer has -- said back through the link
    // it went through. A path no link leads to comes back unchanged.
    std::string guestViewOfRealPath(const std::string& real) const;
    // The path and file URL arguments of a send of `selector` to `cls`, each
    // that climbs out of the guest's bundle put in the guest's registers or on
    // its stack as it is in the guest's home; nothing when the guest has a
    // method of its own for the send. See guestHomeFoldedPath, which says
    // which paths and why.
    void foldPathArguments(CpuState& cpu, const void* cls, const void* sel, const char* selector);
    // The same of a path or URL that is asked to standardise itself, which
    // would follow the link: the string or URL to send it to instead, the
    // caller's to release, or null.
    void* foldedPathReceiver(void* receiver, const char* selector);
    // Whether `path` names one of the things a guest's home is made of: the
    // home itself, its Documents, Library or tmp, or its bundle -- by the
    // link or by the directory the link leads to, however the path is
    // spelled. A device's sandbox let an app fill and empty these and
    // refused to move, rename or remove them; here they are links this side
    // made, and one taken away is a guest with nowhere to write. The file
    // manager and the C calls ask before they move or remove anything. False
    // for everything inside them, and always with IOS32_HOME_GUARD=0.
    bool guestHomeEntry(const std::string& path);
    // Says, once for each guest, that such a move or removal was refused.
    void saidHomeEntryRefused(const char* by, const std::string& path);
    // Where the guest's iCloud key-value store is kept from now on: a plist,
    // Library/SyncedPreferences/<bundle id>.plist in its container as on a
    // device, or nowhere for an empty path -- a store in memory. The next
    // +[NSUbiquitousKeyValueStore defaultStore] makes a store over it;
    // setGuestContainer says where, and the macOS harness, which has no
    // container, can. See Ios32UbiquitousKeyValueStore.
    static void setGuestKeyValueStoreFile(const std::string& path);
    // Where the guest's preferences are kept from now on:
    // <library>/Preferences/<identifier>.plist, as setGuestContainer says
    // for a guest with a container, or the host's own again for an empty
    // identifier. The next Ios32UserDefaults made is over that file. For the
    // macOS harness, which has no container and so no preferences file of a
    // guest's unless it names one.
    //
    // With a `domain`, kept in the preferences daemon's domain of that name
    // instead: a standalone app's, whose file is the process's own. Both are
    // Ios32UserDefaults's to say more of.
    static void setGuestPreferencesFile(const std::string& identifier,
                                        const std::string& library,
                                        const std::string& domain = {});
    // Takes over what somebody else changed in such a domain since, the
    // Settings app above all. Asked as the guest comes back to the front,
    // before it is told: it reads its settings again there.
    static void takePreferencesOthersChanged();
    // Makes `at` a file entry of a bundle overlay: `target` under a second
    // name. The launcher builds a guest a bundle of its own when a person's
    // mod replaces files of it or when an iPad app's resources are named per
    // device -- real directories, and every file an entry made here.
    //
    // The entry is a hard link, so that it is what the file was in the
    // bundle on a device: a regular file to readdir's d_type, to lstat and
    // to the file manager's NSFileType. A guest that lists a directory with
    // its own code is told the type of each entry and commonly takes the
    // regular files and the directories and nothing else. `target` is
    // followed first when it is itself a link, since the entry stands for
    // the file. Where the file system will not make the name -- another
    // volume, a file system without links -- the entry is a symbolic link,
    // which is what all of them used to be.
    //
    // Answers 'h' for a hard link, 's' for a symbolic one and 0 for neither.
    // Static and free of the session: it is called before there is a guest.
    static char makeOverlayFileEntry(const char* target, const char* at);
    // Where the next setGuestContainer makes the home, named outright: the
    // macOS harness, where it makes none, hands over a directory to stand for
    // the launcher's container and another for the home, so that the making
    // of the links can be asked about. The preferences, the keychain and the
    // web databases are left as they were.
    void planGuestContainerAt(const std::string& host_home, const std::string& container) {
        planned_host_home_ = host_home;
        planned_container_ = container;
    }
    // Whether the next setGuestContainer gives the guest this process's own
    // container: its Documents, Library and tmp are the guest's, where in the
    // launcher each guest has a directory of its own under Documents/data.
    // For a standalone app, a process that is one app to the system. What a
    // guest's data directory holds beside those -- its media, and its keychain
    // where the system keeps none for it -- is then in kStandaloneStore. See
    // docs/standalone.md.
    void setGuestHasTheContainer(bool has) { guest_has_container_ = has; }
    // The four calls of a keychain, as Security declares them: each takes the
    // query, a CFDictionaryRef, and the first two answer through a CFTypeRef
    // the caller releases.
    struct Keychain {
        int32_t (*copy)(const void* query, const void** result);
        int32_t (*add)(const void* attributes, const void** result);
        int32_t (*update)(const void* query, const void* changes);
        int32_t (*remove)(const void* query);
    };
    // Whose calls the guest's _SecItem* are from the next setGuestContainer on:
    // the system's, handed over by a host whose process is the guest itself, or
    // with null the store this side keeps for each guest. See case 71.
    void setGuestKeychain(const Keychain* system) { system_keychain_ = system; }
    // The launcher's store of a guest's keychain in a directory named outright,
    // for the macOS harness, whose setGuestContainer makes none.
    static void openGuestKeychainForProbe(const std::string& bundle_id, const std::string& directory);
    // Where, in such a container, the host keeps what is not the app's own.
    static constexpr const char* kStandaloneStore = "Library/ios32";
    // The guest's own executable: the name a licence, a crash report or a log
    // line is keyed on, and the path it was loaded from. Both come out of the
    // guest's bundle, and fall back to the launcher's only when there is no
    // guest bundle to ask -- the macOS harness, or a guest launched by path.
    // One place, because getprogname, _NSGetExecutablePath, dyld's image name
    // and -[NSProcessInfo processName] are four spellings of one question and
    // an app that gets two answers takes the branch meant for neither.
    std::string guestProcessName();
    std::string guestExecutablePath();
    // Whether this nib name is being reported for the first time, so that the
    // line saying a guest's own bundle answered for it is said once per nib
    // and not once per controller built from one.
    bool noteNibLoaded(const char* name) {
        return nibs_loaded_.insert(name ? name : "").second;
    }
    std::set<std::string> nibs_loaded_;
    // The same, for the tab names a guest's own title would have replaced:
    // said once per name, not once per title a controller sets.
    bool noteTabTitleKept(const char* name) {
        return tab_titles_kept_.insert(name ? name : "").second;
    }
    std::set<std::string> tab_titles_kept_;
    // A registered class name with this side's prefix taken off: what the
    // guest compiled against, and the only form it may ever be shown.
    std::string guestVisibleClassName(void* cls) const;
    // Whether an instance of a synthesised class was made by this session
    // rather than by an earlier one -- the classes are shared, the instances
    // are not, and one from a session that has ended has nothing left to run
    // against. Classes and native objects are nobody's stale instance and
    // always answer true.
    bool ownsInstance(const void* obj) const;
    // See the definition: an instance an earlier session made, which is not
    // the same question as "not ours".
    bool isStaleGuestInstance(const void* obj) const;

    // Whether an ivar of a synthesised class holds a handle rather than the
    // guest's own bytes. Asked by the key-value coding fallback, which has
    // only the native Ivar to go on: every guest ivar is reserved as an opaque
    // blob whatever it was declared as -- see materialiseClass -- so the
    // encoding the class carries cannot say, and this is the only record.
    bool holdsObject(const void* ivar) const {
        return object_ivars_.count(ivar) != 0;
    }
    // The scalar a guest's ivar was declared as, where it is one key-value
    // coding wraps in an NSNumber -- c C s S i I l L q Q f d B -- `{` for a
    // struct, which it wraps in an NSValue, and zero for anything else.
    // `bytes` is its width in the guest. See guestKeyKind.
    char scalarIvar(const void* ivar, uint32_t* bytes = nullptr) const;
    static bool keyValueScalar(const std::string& type, uint32_t* bytes = nullptr);
    static bool keyValueStruct(const std::string& type, uint32_t* bytes = nullptr);
    // The type a guest's ivar was declared as, the names of a struct's fields
    // with it; empty for an ivar that is not a guest's.
    std::string guestIvarType(const void* ivar) const;

    // Embedded mode: the host owns UIApplication (the SwiftUI launcher), so
    // the guest's UIApplicationMain must not take the process over. Instead
    // its delegate is instantiated and sent the launch callback, and the
    // guest's UIKit life happens on the host's run loop. See the shim.
    void setEmbedded(bool on) { embedded_ = on; }
    // Where this guest's own resources live. The guest asks NSBundle for its
    // main bundle and builds paths from what it gets back, so pointing that
    // one answer at the app's directory is what lets several guests keep
    // their resources apart inside one host bundle.
    //
    // What the guest is told is not this path but a short link to it; see the
    // definition, and the 199-byte buffer that made it necessary.
    void setGuestBundlePath(const std::string& path);
    // The bundle's path as the guest is told it: the one-character link when
    // there is one, the real directory otherwise. What argv[0] is built on.
    const std::string& guestBundleShownPath() const {
        return guest_bundle_short_.empty() ? guest_bundle_path_ : guest_bundle_short_;
    }
    // The short way named outright, for a host that makes no link of its own:
    // the macOS harness, where setGuestBundlePath leaves none, hands over a
    // link it made itself so that what is told the short way can be asked.
    void showGuestBundleAt(const std::string& link) { guest_bundle_short_ = link; }
    // A file URL into the guest's bundle, said under that link in the shape it
    // came in: one relative to a base is relative to the base's short form
    // still, its own string as it was. The URL itself wherever it leads
    // elsewhere. As guestShortPath is of a path.
    void* guestShortURL(void* url);
    // A framework's answer to `selector`, told in the guest's terms; see
    // retellsResult, which says for which selectors this is asked at all.
    // Answers `result` itself wherever there is nothing to retell.
    void* retoldResult(const char* selector, void* receiver, void* result);
    // NSBundle's answer to a send for the files of a type, with the ones a phone of the
    // guest's day found as well (resourcesTheEraFound); any other answer as it is.
    void* withResourcesTheEraFound(const char* selector, void* receiver, void* result, CpuState& cpu);
    // A URL's string as the guest reads it: `string` itself, or for a guest
    // linked before iOS 7 and a string beginning "file:///" the same one with
    // "localhost" in it, as CFURL and NSURL spelled every file URL then. The
    // respelled string is kept with `url` and lives as long as it does --
    // CFURLGetString is a Get, and its caller holds no reference -- so asking
    // twice answers the same object. Both are objects: an NSURL, an NSString.
    void* eraURLString(void* url, void* string);
    // Where this guest's own writing goes. Every app in the host shares one
    // container, so without this they share one Documents as well: two guests
    // that both save `data.plist` are one guest overwriting the other, and the
    // host's own ios32.log sits in the same directory for either of them to
    // stand on. This gives each bundle id a Documents, a Library and a tmp of
    // its own, and points every directory question the guest can ask at them.
    //
    // What the guest is told is a short container of links rather than the
    // real paths; see the definition.
    //
    // Answers nothing, or what to tell the person where the guest has no home:
    // it must not run then, for it would write where the launcher does.
    std::string setGuestContainer(const std::string& bundle_id);
    // What it says for the NSError that kept it from making one.
    static std::string whyNoHome(const void* error);
    // Ends the session: the guest stops executing, stops being heard and
    // stops being seen. Everything it allocated is deliberately left alive --
    // a CADisplayLink or a queued callback can still fire after this, and it
    // must find a bridge that politely does nothing rather than freed memory.
    // A relaunch builds a fresh bridge beside this one.
    void shutdown();
    bool isShutDown() const { return shut_down_; }
    // Whether a wait a libc call is making on this thread is to end without
    // what it waits for: the session is over, or the thread was cancelled.
    bool waitIsCutShort() const { return shut_down_ || cancelledHere(); }

    // Forgets the guest's image and the interpreter that was running it, so
    // that the caller can free both, and answers whether it did.
    //
    // The bridge stays -- shutdown()'s note says why and it stands -- but the
    // bridge is also the only thing that keeps the image reachable, and an
    // image is the largest thing a session owns: a guest's can be a hundred
    // megabytes of private file mapping, and six launches of one took the
    // process from 17 MB to 222 MB with every byte of every earlier one still
    // resident. Nothing
    // reads either of these except guest code being executed, and after
    // shutdown() none can be: callGuest, pumpThreads and idlePump all refuse
    // on shut_down_. This is where that is checked rather than assumed.
    bool releaseGuestCode();

    // Gives back every reference the handle table took, once releaseGuestCode
    // has answered yes; answers how many objects it let go of.
    //
    // handleFor retains what it hands the guest twice -- once for the table,
    // once against a count coming up short -- and nothing gave either back,
    // so every object a guest ever touched lived for the rest of the process.
    // That is a guest's 33 MB of decoded textures at every stop, on the phone
    // and on the simulator alike: leaks --trace from one of its CGImages ends
    // in this table. Neither reason outlives the session. The table exists so
    // that a token the guest holds is never a dangling pointer, and there is
    // no guest left to hold one; the second reference was taken against a
    // guest release reaching an object the guest had no reference to, which
    // the ledger has refused since the night after it went in. See
    // guestMayRelease.
    size_t releaseHandles();
    // What a stop's give-back did not reach in its two seconds is given back
    // on later turns of the main thread rather than let go of; see
    // HandlesLeft in the bridge. How many entries this bridge still has to
    // come to; one such turn, which the main queue takes by itself; and what
    // a launch calls before it makes anything, to finish whatever is left
    // within `seconds` and let go of what is not done by then. All on the
    // main thread.
    size_t handlesLeftForLater() const;
    static void giveBackOnALaterTurn();
    static void finishGivingBack(double seconds);
    // For m32run's probes only: the stop's two seconds, as something shorter.
    void setGiveBackBudgetForProbe(double seconds) { give_back_budget_ = seconds; }

    // The guest's own instances that are still alive once its code can no
    // longer run, taken apart on this side; answers how many.
    //
    // An instance of a class this bridge synthesised lives in the guest window
    // and is torn down by its own -dealloc, which is guest code -- refused
    // from the moment the session is shut down. And a guest's object graph is
    // held together by the guest: its singletons hold its window, its window
    // its views, its controllers their models, every one of those references a
    // count that only the guest's own -release could take back. So none of
    // them ever went, and each held what UIKit had given it -- its layer and
    // the drawables behind it, its subviews, the backing stores they drew into.
    // Different apps run in turn in one process grew by some fifteen megabytes
    // of footprint each.
    //
    // Each is taken out of every view hierarchy, destructed -- which is what
    // releases the layer and the rest of UIKit's own ivars, and clears every
    // weak reference to it -- and marked with the corpse class a recycled
    // instance gets, so that a reference something outside still holds finds
    // an object that answers nothing and whose retain and release move
    // nothing. Its block is not handed out again: something may still point at
    // it.
    void noteGuestInstance(const void* obj);
    size_t tearDownGuestInstances();
    // Before either: a reference to everything a send still out uses. See
    // SendOutside.
    void holdWhatSendsUse();

    // A run loop a guest send turns on a thread of its own, turned here
    // rather than by NSRunLoop so that the end of the session can stop it.
    // Answers false for every send it does not turn, and the caller then makes
    // that send the way it always has. `storage` is the send's words as
    // msgSend marshals them, receiver and selector first; `ret` is where a
    // -runMode:beforeDate: answer goes. See the definition.
    bool turnGuestRunLoop(void* receiver, const char* sel,
                          const std::vector<uint64_t>& storage, void* ret);
    // And the same for -[NSCondition wait] and -waitUntilDate:, which a guest
    // thread can otherwise sit in for ever once nothing is left to signal it.
    // Same contract as the one above. See the definition.
    bool waitGuestCondition(void* receiver, const char* sel,
                            const std::vector<uint64_t>& storage, void* ret);
    // Stops every loop the one above and the one below are turning, and
    // refuses every one asked for afterwards. shutdown()'s.
    void stopGuestRunLoops();
    // The guest's CFRunLoopRun and CFRunLoopStop. The first is a bounded turn
    // on the main thread and the real thing -- back when the loop is stopped
    // or has nothing left to run -- on any other; `frame` is the guest's r7,
    // for the line that says a nested main turn was taken. The second is the
    // real call, written down first where a run that is between two passes
    // will find it; `loop` is a CFRunLoopRef. See the definitions.
    void guestCFRunLoopRun(uint32_t frame);
    void guestCFRunLoopStop(const void* loop);

    // The two ways a guest run ends the way it would have ended the app on a
    // phone. Neither is a gap in this emulator: an app that did either of them
    // in 2011 was an app that stopped, and the words a person is owed are
    // different enough for each to be worth telling apart.
    enum class Death {
        // It touched memory it does not have.
        MemoryFault,
        // It let an Objective-C exception out of a callback -- past its own
        // frames, which have no handlers, and past this bridge's boundary.
        Exception,
    };

    // Told once, when a guest run ends that way. `detail` is where it
    // happened, in the runtime's own words.
    //
    // It is called from wherever the guest died -- so from inside whatever
    // callback was running, with UIKit part way through it -- and must not
    // tear anything down from there. Refusing is this side's whole share of
    // the work; taking the session off the screen is the host's, a turn later.
    using DeathHandler = void (*)(Death kind, const char* detail);
    void setDeathHandler(DeathHandler h) { on_death_ = h; }

    // The guest died. Nothing guest-side runs after this, which is what keeps
    // the session standing for the turn or two the host needs to take it away:
    // the callbacks that go on arriving meanwhile find a bridge that declines,
    // exactly as they do after shutdown().
    //
    // Except while the session is being closed. A fault inside the
    // -applicationWillTerminate: this side sends on the way out is a fault in
    // a process a device was already ending, and nobody saw it there. A guest
    // can fault in its terminate handler every time it is closed
    // during its load, and the launcher answered every close with an alert
    // saying it had stopped, counting up "15 times in the same place". It
    // still stops guest code; it is only not reported as a crash.
    void noteGuestDeath(Death kind, const char* detail) {
        if (died_) return;
        died_ = true;
        if (going_away_.load(std::memory_order_relaxed)) {
            noteDeathOnTheWayOut(detail);
            return;
        }
        if (on_death_) on_death_(kind, detail);
    }
    void noteDeathOnTheWayOut(const char* detail);
    // The guest called exit() and the host is ending the session for it.
    // Nothing guest-side runs after this either, for the reason nothing runs
    // after a death: on a device the process is gone, every thread with it.
    // Refused the same way -- callbacks that arrive, and the calls already in
    // flight at their next slice or trap (see callGuest) -- and with no death
    // handler, because an app that quits has not crashed. What it fixes is
    // the stop itself: the host's answer to an exit is queued on the main
    // thread, and a main thread kept inside a guest callback, waiting on a
    // thread that has just exited, never reaches it. And the goodbyes the
    // stop sends are refused too, which a device never sends after an exit:
    // a guest's -applicationWillResignActive:, sent after its own exit(0),
    // faults in a renderer that is half way to gone.
    void noteGuestQuit() { died_ = true; }
    // Asked alongside isShutDown() by anything that arrives from outside a
    // guest run -- a notification block, a framework's own queue -- and would
    // otherwise call in during the turn between the death and the teardown.
    bool isDead() const { return died_; }
    // Run at the pump's safe point. See host_work_.
    void queueHostWork(void (^work)());
    // How many callbacks have been refused since the session ended, counting
    // this one. Atomic because the trampoline that asks runs on whatever
    // thread a framework called back on.
    uint64_t refusedAfterDeath() {
        return refused_after_death_.fetch_add(1, std::memory_order_relaxed) + 1;
    }
    // And how many have failed while it was alive, counting this one -- the
    // budget their log lines are written on. Per session, so that one app's
    // loop does not spend the next one's.
    uint64_t failedWhileAlive() {
        return failed_while_alive_.fetch_add(1, std::memory_order_relaxed) + 1;
    }

    // Makes the next callback into the guest raise, once. The crash test's
    // third mode -- see IOS32_CRASHTEST -- and the only way to produce the
    // failure trampolineEntry catches without an app that has one to hand.
    // Armed from the main queue and read from whichever thread the next
    // callback arrives on, which is why it is atomic.
    void raiseInNextCallback() { raise_in_callback_ = true; }
    bool takeRaiseInCallback() { return raise_in_callback_.exchange(false); }

    // The UIWindows the guest has shown, in the order it showed them. The host
    // has no other way to find them: they are the guest's own, made through
    // UIKit rather than handed out by anyone here.
    const std::vector<void*>& guestWindows() const { return guest_windows_; }
    // The window -[UIApplication keyWindow] is answered with: the last one
    // the guest made key, where it has not let go of it. Null while the guest
    // has shown none. See the definition.
    void* guestKeyWindow();
#if TARGET_OS_IPHONE
    // Lays out the guest's visible windows now, rather than when UIKit next
    // comes to them. See the definition.
    void layOutGuestWindows();
    // Draws what the guest's visible windows owe a first picture of, now. For
    // the launch's settle, after the layout. See the definition.
    void displayGuestWindows();
    // Posts the device orientation the launch asked to hear of, where the
    // guest observes it by now. For the end of the launch, after the picture.
    // See the definition.
    void tellTheOrientationTheLaunchAskedFor();
#endif
    // Every window over the screen, and what each answers where the bars are.
    void reportWindowsOverTheScreen() const;

    // Takes a guest UIWindow onto the host's scene and remembers it for the
    // teardown. Called for a window the guest shows itself, and again after
    // launch for one it never showed: a nib can carry a window marked visible
    // at launch, which UIKit puts on screen without the app ever sending it
    // anything, so waiting to be told would mean waiting for ever.
    void adoptWindow(void* window);
    // A window of the system's own that the guest's era saw among its windows
    // for as long as it was up -- the 3.1 film player's -- taken onto the
    // screen as adoptWindow takes the guest's, listed after them and key
    // while it is up, and taken off and out of the list again. See the
    // definition.
    void putUpSystemWindow(void* window);
    void takeDownSystemWindow(void* window);
    // A window the guest made and has given back its last reference to; see
    // the definition. And one of those the guest has shown again after all.
    void takeDownWindowLetGo(void* window);
    void windowCameBack(void* window);
    // The end of a main turn, for the ones somebody else had at the release.
    void sweepWindowsLetGo();
    // And for the root controllers the launcher gave the guest's windows.
    void sweepRootsLetGo();
    bool rootIsLetGo(const void* controller) const;
    // A window on its way out: whether what UIKit tells a controller of it
    // waits for the window's end, and that end. See hearTheWindowsEnd.
    bool waitsForAWindowsEnd(const void* controller, const std::string& selector);
    void windowHasEnded(const void* ending);

    // Bump allocator over the guest heap, used by the +allocWithZone: override
    // installed on every synthesised class. Blocks this session has issued and
    // had back come out of here again; everything else moves forward only.
    uint32_t allocGuest(size_t size);
    // An instance whose teardown has finished, offered back to the allocator.
    // Call it only after objc_destructInstance: that is what stops the process
    // reading the address as an object. `size` is the class's instance size,
    // read before the teardown because after it there is no class to ask.
    // Anything that is not this session's own is ignored, so both dealloc paths
    // can call it without checking first.
    void recycleInstance(const void* obj, size_t size);
    // A guest __weak variable at `slot` now names `referent`; zero when that
    // referent is one of this session's instances and is recycled. See the
    // weak arm of the ARC runtime.
    void noteGuestWeakSlot(uint32_t slot, uint32_t referent);
    void clearGuestWeakSlotsOf(uint32_t addr);
    // Guest address of a selector's name string, allocated on first use.
    uint32_t guestSelector(const char* name);
    // The image's +load methods, in the order dyld runs them -- each class's
    // after its superclass's, then the categories' -- as (self, imp) pairs:
    // self is the word the guest names the class by, and the imp is the
    // guest's own. See guestLoadMethods.
    std::vector<std::pair<uint32_t, uint32_t>> guestLoadMethods(const Image& img, uint32_t slide = 0);
    // Guest-resident copy of a native C string. `limit` is how far it may
    // run before it is taken for something that is not a string at all.
    uint32_t guestCString(const char* s, size_t limit = 64 * 1024);
    // The same for a string whose characters are `unit` bytes each, 2 or 4,
    // which ends at the first unit that is all zero and not at the first
    // zero byte. See returnedCStringUnit.
    uint32_t guestWideCString(const void* s, size_t unit, size_t limit = 64 * 1024);
    // A list the host keeps for the life of the process -- the encodings
    // CoreFoundation converts, the ones NSString does -- as an array of the
    // guest's words with `end` after the last, or zero where there is no room
    // for it. The caller keeps the address for the session.
    uint32_t guestWordList(const std::vector<uint32_t>& words, uint32_t end);
    // +[NSString availableStringEncodings] as the guest reads it; see the arm
    // in msgSend.
    uint32_t guestStringEncodings();
    // The NSBundle of the embedded framework whose image holds `addr`, or
    // null; see +[NSBundle bundleForClass:].
    void* frameworkBundleHolding(uint32_t addr);
    // Whether what a bundle's executable holds is loaded here: the guest's own
    // bundle, or the directory of a framework it embeds.
    bool bundleIsLoadedHere(const void* bundle) const;
    // The library image whose segments hold `addr` -- never the app's own,
    // which is images()[0] -- or null.
    const Image* libraryHolding(uint32_t addr) const;
    // Whether a synthesised class is the Swift runtime's own -- defined, or
    // descended from one defined, in a libswift image the app brought.
    bool isSwiftRuntimeClass(const void* cls) const;
    // The host's Protocol for a guest protocol_t, made with what it
    // incorporates when the runtime has none of that name.
    void* hostProtocolForGuest(uint32_t entry, int depth);
    uint32_t guestShadowClass(void* cls);
    uint32_t guestShellFor(void* obj);
    // A Mach-O header per loaded image, laid out in guest memory for a guest
    // that walks images rather than being told about them. See
    // synthesiseMachHeaders.
    const std::vector<std::pair<uint32_t, uint32_t>>& machHeaders();
    std::vector<std::pair<uint32_t, uint32_t>> mach_headers_;
    bool mach_headers_made_ = false;
    // The guest's own method lookup, walked in guest memory. For an object
    // whose class this side could not make there is no host class to ask.
    uint32_t guestImpByWalking(uint32_t guest_obj, const char* sel_name,
                               std::string* types) const;
    // How often that walk has been made, and how many method names it read
    // out of guest memory to compare, for a probe that counts what a send
    // cost.
    static uint64_t methodListWalks();
    static uint64_t methodListNamesRead();
    // How many classes a send asked guest_imps_ and guest_imps_withdrawn_
    // about on its way up the receiver's chain to learn whether the guest
    // has a method for the selector at all; see guest_imp_sels_.
    static uint64_t guestImpClassesAsked();
    // A token for runtime metadata that is not an object; see opaques_.
    uint32_t opaqueHandle(const void* p);
    // The same for a pointer the runtime handed over as a Method, an Ivar or
    // an objc_property_t, which is known to be no object and is recorded so
    // without the test opaqueHandle makes. See metadataHandle.
    uint32_t metadataHandle(const void* p);
    uint32_t mintOpaque(const void* p, bool plain);
    // Reads the frameworks' protocols off the main thread, once for the
    // process, for the first of a guest's methods to be registered: see
    // protocolEncodings. For a host to call as it starts.
    static void readProtocolsAhead();
    // How many have been read, and what they say of one method, for a probe.
    static size_t protocolsRead();
    static const char* encodingTheProtocolsGive(const char* selector);
    // How often the runtime's whole class list has been read to answer
    // whether an address is a class, for a probe that counts what a call cost.
    static uint64_t classListRebuilds();
    // How many times an address was asked whether it is a registered class
    // (isRegisteredClass), by anything in this process: a lock and a lookup
    // each. A send asks it of its receiver's first word, and a probe counts
    // how often.
    static uint64_t classAsks();
    // A token for a Method, and the class it was asked of, kept together.
    //
    // A Method does not say which class it came from -- libobjc's method_t has
    // no back pointer -- and this side needs one to install a guest function
    // as an implementation: what it installs is a trampoline, and a trampoline
    // is added to a class. So the class is remembered where it is still in
    // hand, which is the only place either runtime ever has it. `class_method`
    // picks the metaclass, because that is where a +method lives and where
    // addGuestMethod has to put its replacement.
    uint32_t methodHandle(const void* m, void* cls, bool class_method);
    // Which class each Method token above was handed out for.
    std::unordered_map<const void*, void*> method_owner_;
    // The method of its own a class was given before the guest changed the one it takes from above,
    // by the class and the selector: see methodOfTheClassAsked.
    std::map<std::pair<const void*, const void*>, const void*> methods_given_;
    const void* opaqueFor(uint32_t token) const;
    // Guest-resident copy of an NSData's storage. A pointer into a native
    // object is the one shape of return value the marshaller can neither pass
    // through nor refuse: the guest is entitled to read it, and the address it
    // is holding has to be one it can reach.
    uint32_t guestData(void* data);
    // The word an ivar of one of the guest's own classes occupies, or null for
    // any other ivar. The guest's ivars are registered as opaque blobs of the
    // guest's own size (see materialiseClass), so the runtime's object_getIvar --
    // which reads a whole host id -- reads past a four-byte one. For an
    // instance laid out the guest's way it is the word in the guest's block.
    uint32_t* guestIvarWord(void* target, const void* ivar) const;
    // The same for an ivar of any width: where `size` bytes of it are, or
    // null where the ivar is not one registered opaque or is narrower.
    uint8_t* guestIvarBytes(void* target, const void* ivar, uint32_t size) const;
    // Where a guest method that returns a struct is told to put it. A struct
    // wider than a register comes back through a buffer the caller owns, and
    // the caller here is native code whose buffer the guest cannot reach, so
    // one has to exist at a guest address. There is a slot per live call: a
    // method filling its buffer may call out and be re-entered, and the inner
    // call must not write over what the outer one has written so far. Zero if
    // the struct is wider than a slot or there is no slice left.
    uint32_t structReturnSlot(uint32_t size);
    // Where a '^' argument whose target is eight bytes here and four in the
    // guest travels. The callee writes through the pointer it is handed, so
    // the guest's own slot cannot be it: the four bytes past the end of it
    // belong to something else of the guest's. A cell per argument, and a set
    // per live call for the reason structReturnSlot has one. Zero when there is
    // no slice left or the argument is past the last cell, and the argument
    // then travels as the bare pointer it always did.
    uint32_t wideArgSlot(size_t arg);
    // What this side's copy of a slot the callee may answer through -- the
    // error of a call, a second answer -- holds while the call is made: the
    // object the guest's word names, or nil for none. A word that names
    // nothing, which a variable the guest never set holds, is the mark: an
    // object that is nobody's, so that a callee that writes nil there is told
    // from one that writes nothing. A copy still as it was filled is not
    // written back; see takeOutCellBack.
    void* slotObject(uint32_t word);
    // Says whose slot a cell of wideArgSlot's stands for while the call it is
    // lent to is made, and with a zero that the call is over.
    void lendWideArgSlot(uint32_t cell, uint32_t slot);
    // The word a guest is handed for an address in its window: its own slot
    // where the address is of a cell lent for one, and the address otherwise.
    // A callee of the host's may turn out to be the guest again -- a class
    // key-value observing made below one of the guest's, an invocation it
    // forwards -- and in the guest's terms a cell is no slot: it reads the low
    // half of a host pointer there and writes four bytes of eight.
    uint32_t guestWordFor(const void* p) const;
    GuestMemory& memory() { return memory_; }

    // The guest address a data symbol was bound to, or 0 if this guest does
    // not import it. Read back out of the first site dyld would have filled
    // in, because that is where bindDataSymbols put it and there is no table
    // beside it -- a symbol answered by inspection has no name to look up.
    //
    // What needs it is __dynamic_cast, which has to tell one kind of
    // type_info from another and can only do that by which of the three
    // __cxxabiv1 vtables the object's vptr names. Those are data symbols this
    // side binds, so this side knows the three addresses; the guest's own
    // static initialisers wrote them into every type_info before main.

    uint32_t boundDataSymbol(const char* symbol) const {
        for (const Import& imp : loader_.imports()) {
            if (imp.sites.empty() || imp.symbol != symbol) continue;
            // Minus that site's addend: the caller wants the symbol, and what
            // the slot holds is the symbol plus whatever the bind asked for.
            return memory_.read<uint32_t>(imp.sites.front()) - imp.addend(0);
        }
        return 0;
    }

    // The same symbol, as dlsym answers it: the variable's address, which is
    // what the bind wrote into the guest's slot -- and not the slot.
    //
    // What needs this is dlsym. A runtime that resolves a framework's constants
    // by name -- the Facebook SDK's FBSDKDynamicFrameworkLoader is the one
    // here, and it does it for every kSec* the keychain uses -- writes
    //
    //     static CFTypeRef* p = dlsym(handle, "kSecClassGenericPassword");
    //     return *p;
    //
    // and dereferences once. The guest's own code dereferences the slot twice
    // -- the slot holds the variable's address, and the variable the handle;
    // bindDataSymbols writes a cell's address there for exactly that reason --
    // so the slot itself was one indirection short. RegexKitLite asks for
    // UIApplicationDidReceiveMemoryWarningNotification this way, got the cell
    // in place of the string, and handed it to -addObserver:selector:name:
    // object:, where CoreFoundation hashed it as an object and faulted.
    //
    // Minus the site's addend, since the slot holds symbol+N and dlsym is
    // asked for the symbol. Nothing for a slot the bind never filled, or one
    // holding an import trap, which is a function's answer and not a
    // variable's.
    // A cell holding a constant the guest never imported, for dlsym to answer
    // with. See the definition. `any_object` also answers for a name off the
    // list whose variable holds an object, which only a framework's handle
    // asks: the guest's own images are searched after this, and any other
    // variable after them (variableNamed).
    uint32_t namedObjectCell(const char* name, bool any_object = false);
    // The word for a framework class asked for by its symbol, as dlsym spells
    // it -- "OBJC_CLASS_$_ACAccountStore" -- or 0 when the name is not one.
    // See the definition.
    uint32_t classSymbolWord(const std::string& name);
    // For the fatal-signal handler, which may not allocate: the guest's pc,
    // its return address and the r7 chain above it on this thread, written
    // into `out` as one line. 0 when this thread is not running a guest.
    static size_t signalGuestWhere(char* out, size_t cap);
    // Whether a hand-written bridge here has a row for this name -- which is
    // only ever true of a name one really answers. dlsym asks, for a
    // function resolved by name rather than imported.
    static bool answersByName(const std::string& sym) { return dispatchSection(sym) != 0; }

    // The address std::string's _S_empty_rep() answers: the empty
    // representation the guest imported, or one made for it when it imported
    // the function and not the storage. See the definition.
    uint32_t emptyStringRep();

    uint32_t boundDataSymbolAddress(const char* symbol) const {
        for (const Import& imp : loader_.imports()) {
            if (imp.sites.empty() || imp.symbol != symbol) continue;
            const uint32_t held = memory_.read<uint32_t>(imp.sites.front());
            if (!held || Loader::isTrap(held)) return 0;
            return held - imp.addend(0);
        }
        return 0;
    }
