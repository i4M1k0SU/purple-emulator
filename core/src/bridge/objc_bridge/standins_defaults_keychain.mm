// Part of core/src/bridge/objc_bridge.mm: NSUserDefaults and NSProcessInfo as the guest sees them, property-list sanitising, and the guest's keychain.
// NSUserDefaults, kept in the guest's own container instead of the host's.
//
// Foundation's own answer here is the launcher's: +standardUserDefaults reads
// and writes the preference domain of the *running application*, and the
// running application is jp.i4m1k0su.ios32. So every guest that ever asked
// wrote into one plist beside the launcher's own settings, and that is wrong
// three ways over.
//
// Keys collide. `PlayerId`, `highScore`, `firstRun` are what an app of this
// era calls things, and one key space for every app means the second app to
// use a name reads the first one's value -- the same fault as the class names
// and the short bundle link, both of which are already per-app for exactly
// this reason.
//
// Nobody can reach the file. The host's Library/Preferences is not shown by
// the Files app and never has been, so a person holding the plist their own
// phone wrote in 2011 had nowhere to put it. Under `data` they do: the guest's
// Library *is* Documents/data/<id>/library -- see setGuestContainer -- so
// ~/Library/Preferences/<id>.plist, which is where these preferences have
// always lived as far as the guest is concerned, is a directory a person can
// open, read and drop a file into.
//
// And deleting the app left the settings behind, because they were never in
// anything the delete walked. Now they are inside `data/<id>`, which is the
// first thing removeGuestData takes.
//
// A class of ours rather than -[NSUserDefaults initWithSuiteName:], which is
// the short way to get a second domain and puts its file in the host's own
// Library/Preferences -- the one directory this exists to get out of.
//
// A *subclass* of NSUserDefaults, though, and that is deliberate. The API is
// counted out below and every one of its methods is overridden here, but the
// cost of having missed one should be the old shared behaviour rather than a
// guest that dies on an unrecognised selector: NSUserDefaults is what a
// missed message finds.
//
// The whole of NSUserDefaults, from the SDK header, is 2 class methods and 36
// instance methods; all 38 are below, plus the two KVC accessors, which
// Foundation answers for an arbitrary default and which therefore have to be
// answered here too.
//
// Two doors into the same store. One is shut now; the other is still worth
// knowing about because it does not fail loudly.
//
// The first was CFPreferences -- the App family acts on the same search list
// NSUserDefaults does, and its bridges were generated from the SDK, so a guest
// calling CFPreferencesSetAppValue was answered by the real one and wrote into
// the launcher's domain exactly as before. It was left alone on the grounds
// that no app here used it, with the note that census would not catch the
// first one that did, because the import already had an answer, and that the
// symptom would be a key appearing in the host's plist instead of the guest's.
// Guests that import CopyAppValue, SetAppValue and AppSynchronize came; the
// family is hand-written in cg_bridge.mm now and comes back through
// -guestDefaults, so both doors open on the same store.
//
// The second is the class asked for by name. Substitution happens where the
// linker left a class reference, so NSClassFromString(@"NSUserDefaults") gets
// Foundation's -- the same gap every substitution above has, and left the same
// way.
//
// In a standalone app (docs/standalone.md) the store is kept somewhere else.
// The process has the app's own identifier there, so the file the paragraphs
// above keep for the guest is the one the preferences daemon keeps for the
// process, and two writers of one file lose each other's keys: the daemon
// writes back the whole of what it read at the start. So the daemon is asked
// to keep the guest's as it keeps any app's, in the domain of that name, and
// everything else about the class is as it was. Only the keys that changed
// are sent to it, since a framework of the host's may have put one of its own
// beside them, and what somebody else changed is taken from it: the Settings
// app writes there, from the app's own Settings.bundle.
@interface Ios32UserDefaults : NSUserDefaults {
    // The plist, and the identifier whose domain it is. Held per instance
    // rather than read from the globals below, so that a defaults object a
    // stopped guest still holds goes on meaning that guest's file.
    NSString* _path;
    NSString* _identifier;
    // The preferences daemon's domain the store is kept in instead, or nil
    // when it is the file.
    NSString* _domain;
    // This app's persistent domain: everything the guest has written.
    NSMutableDictionary* _store;
    // The suites whose stores are read after this one; see -addSuiteNamed:.
    NSMutableArray* _suites;
    // -registerDefaults:, the last entry of every search list, a suite's too,
    // so one for the session. Never persisted, which is what "registered"
    // means.
    NSMutableDictionary* _registered;
    // -setVolatileDomain:forName:, keyed by domain name. Not in any search
    // list, and the header says as much.
    NSMutableDictionary* _volatiles;
    // The launcher's own command line, read once. It is the top of the search
    // list, so every read consults it, and it cannot change under a running
    // process -- asking Foundation to build the dictionary again for each read
    // would be the most expensive thing in a guest that reads a default per
    // frame.
    NSDictionary* _arguments;
    // The keys whose value is a container read from the file and still the
    // one read: the defaults' own, which the guest is answered as it is and
    // may write into. See -initWithSuiteName:.
    NSMutableSet* _own;
    // What the file was last written as, so that a container handed back
    // unchanged is not a file write. For a domain, what it is known to hold:
    // the changes on either side are told from it.
    NSData* _flushed;
}
- (void)ios32Flush;
- (void)ios32OwnChanged;
- (void)ios32TakeWhatOthersChanged;
@end

// Whether a container the guest's preferences file held is answered as the
// defaults' own mutable object. IOS32_PREFS_MUTABLE=0 answers the immutable
// one, as it used to.
static bool ios32PrefsOwnContainers(void) {
    static const bool off = [] {
        const char* v = getenv("IOS32_PREFS_MUTABLE");
        return v && strcmp(v, "0") == 0;
    }();
    return !off;
}

// This session's preferences file and the identifier it belongs to, or nil
// when the guest has no container of its own -- the macOS harness, or an iOS
// container that could not be made. Both of those keep the old behaviour: the
// class is not substituted at all and the guest gets Foundation's, which is
// what it had before this existed. Degrading to a store nothing writes to disk
// would be the one outcome worse than sharing the host's.
static NSString* g_guest_prefs_path = nil;
static NSString* g_guest_prefs_id = nil;
static NSString* g_guest_prefs_domain = nil;
static Ios32UserDefaults* g_guest_prefs = nil;
// Every store of this session by where it is kept, the guest's own among them:
// however many objects a guest makes for one, what is written through one is
// read through another, and none writes out a file without the others' keys.
// Under the lock of the class.
static NSMutableDictionary<NSString*, Ios32UserDefaults*>* g_guest_stores = nil;
static NSMutableDictionary* g_guest_registered = nil;

// Points the class at this guest's file, or at the domain the preferences
// daemon keeps for it. Called from setGuestContainer, which is the one place
// that knows both halves of the answer.
static void Ios32SetGuestPreferences(NSString* identifier, NSString* library,
                                     NSString* domain) {
    [g_guest_prefs_path release];
    [g_guest_prefs_id release];
    [g_guest_prefs_domain release];
    g_guest_prefs_path = nil;
    g_guest_prefs_id = nil;
    g_guest_prefs_domain = nil;
    // The last guest's defaults object is forgotten rather than released: the
    // guest that owns it is gone but its objects are not -- a queued callback
    // may still reach it -- and it carries its own path, so a late write still
    // lands in the right file. One small dictionary per launch.
    g_guest_prefs = nil;
    g_guest_stores = nil;
    g_guest_registered = nil;
    if (!identifier.length || !library.length) return;

    NSString* dir = [library stringByAppendingPathComponent:@"Preferences"];
    NSError* err = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:&err]) {
        NSLog(@"ios32: could not make %@ (%@); the guest's preferences stay the "
               "host's",
              dir, err.localizedDescription);
        return;
    }
    // Made now rather than at the first write, and for the reason
    // setGuestContainer makes the rest of the container now: a directory
    // nobody can see is a directory nobody puts a file in, and putting the
    // plist from the phone this app was bought on into it is the whole point
    // of the move.
    g_guest_prefs_path =
        [[[dir stringByAppendingPathComponent:identifier]
            stringByAppendingPathExtension:@"plist"] retain];
    g_guest_prefs_id = [identifier copy];
    g_guest_prefs_domain = domain.length ? [domain copy] : nil;
}

// Whether the guest gets its own; see bindClasses, which asks before it
// substitutes the class.
static bool Ios32GuestPreferencesAvailable(void) { return g_guest_prefs_path != nil; }

// Where the preferences of a suite are, which is a domain of its own name: beside
// the guest's, or where the name says if that is a path. Nil for the guest's own.
static NSString* ios32SuitePath(NSString* suite) {
    if (!g_guest_prefs_path || ![suite isKindOfClass:NSString.class] || !suite.length ||
        [suite isEqualToString:g_guest_prefs_id] || [suite isEqualToString:NSGlobalDomain])
        return nil;
    NSString* file = [suite.pathExtension isEqualToString:@"plist"]
                         ? suite : [suite stringByAppendingString:@".plist"];
    if (file.isAbsolutePath) return file;
    return [file containsString:@"/"]
               ? nil
               : [g_guest_prefs_path.stringByDeletingLastPathComponent
                     stringByAppendingPathComponent:file];
}

// A property list's dictionary, or nil for bytes that are not one's.
static NSDictionary* ios32PlistDictionary(NSData* bytes,
                                          NSPropertyListMutabilityOptions how) {
    if (!bytes) return nil;
    id had = [NSPropertyListSerialization propertyListWithData:bytes
                                                       options:how
                                                        format:nullptr
                                                         error:nullptr];
    return [had isKindOfClass:NSDictionary.class] ? had : nil;
}

// What the preferences daemon holds in a domain, as the bytes a file of it
// would have. Never nil: a domain nobody has written is an empty one.
static NSData* ios32DomainBytes(NSString* domain) {
    CFPreferencesSynchronize((CFStringRef)domain, kCFPreferencesCurrentUser,
                             kCFPreferencesAnyHost);
    CFDictionaryRef held = CFPreferencesCopyMultiple(
        nullptr, (CFStringRef)domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSData* bytes = [NSPropertyListSerialization
        dataWithPropertyList:held ? (id)held : @{}
                      format:NSPropertyListBinaryFormat_v1_0
                     options:0
                       error:nullptr];
    if (held) CFRelease(held);
    return bytes ?: [NSData data];
}

@implementation Ios32UserDefaults

// +standardUserDefaults is how every one of these apps asks; the rest of the
// class methods exist because the header has them.
//
// Built on the first ask rather than beside the container, because a guest
// that never mentions preferences should not have a file made for it: an empty
// plist in the Files app is a thing a person has to work out the meaning of.
+ (NSUserDefaults*)standardUserDefaults {
    if (!g_guest_prefs) g_guest_prefs = [[Ios32UserDefaults alloc] init];
    return g_guest_prefs;
}

+ (void)resetStandardUserDefaults {
    // What the header promises: the shared instance is dropped and the next
    // ask builds another. Everything it held is on disk already -- see
    // -ios32Flush and why it runs on every change -- so the new one reads back
    // what the old one had. Dropped means forgotten rather than released, for
    // the reason Ios32SetGuestPreferences gives: a guest that kept hold of the
    // old one is still entitled to it.
    [g_guest_prefs ios32Flush];
    @synchronized(Ios32UserDefaults.class) {
        if (g_guest_prefs_path) {
            [g_guest_stores[g_guest_prefs_path] retain];
            [g_guest_stores removeObjectForKey:g_guest_prefs_path];
        }
    }
    g_guest_prefs = nil;
}

- (instancetype)init { return [self initWithSuiteName:nil]; }

// The one initialiser, because it is the superclass's designated one and an
// override of that has to be where the work happens.
//
// A suite is a domain of its own, which an app shares with the others of its
// group: what is kept under one name is not found under another, and a guest that
// moves its settings from the one to the other counts on that. In a standalone
// app the preferences daemon keeps it, and one named for a group the signature
// has is the group's, where the maker's other apps read it (docs/standalone.md).
//
// The file and the identifier are taken now and kept, rather than read from
// the globals on every use: a defaults object a stopped guest still holds goes
// on meaning that guest's file even after the next one has claimed the
// globals.
- (instancetype)initWithSuiteName:(NSString*)suite {
    NSString* const other = ios32SuitePath(suite);
    NSString* const place = other ?: g_guest_prefs_path;
    // A class of the guest's below this one is what the guest made it.
    if (place && object_getClass(self) == Ios32UserDefaults.class) {
        @synchronized(Ios32UserDefaults.class) {
            if (Ios32UserDefaults* there = g_guest_stores[place]) {
                [self release];
                return [there retain];
            }
            if (!g_guest_stores) g_guest_stores = [[NSMutableDictionary alloc] init];
            if (!(self = [self ios32InitAt:place named:other ? suite : nil])) return nil;
            g_guest_stores[place] = self;
            return self;
        }
    }
    return [self ios32InitAt:place named:other ? suite : nil];
}

- (instancetype)ios32InitAt:(NSString*)place named:(NSString*)suite {
    if (!(self = [super initWithSuiteName:nil])) return nil;
    _path = [place copy];
    _identifier = [suite ?: g_guest_prefs_id copy];
    _domain = [g_guest_prefs_domain ? suite ?: g_guest_prefs_domain : nil copy];
    if (!g_guest_registered) g_guest_registered = [[NSMutableDictionary alloc] init];
    _registered = [g_guest_registered retain];
    _volatiles = [[NSMutableDictionary alloc] init];
    _arguments = [[NSUserDefaults.standardUserDefaults
        volatileDomainForName:NSArgumentDomain] copy];
    // What an earlier session left, read with its containers mutable, nested
    // ones included, and kept as read: -objectForKey: answers the object
    // itself, so a dictionary or an array out of the file is the same mutable
    // object every time it is asked for, and it lives as long as the defaults
    // keep it. That is what the system's did on a device of these apps'
    // years, whatever the documentation said of immutable values, and apps
    // were written on it without knowing: a guest may keep
    // [defaults objectForKey:@"..."] as its settings and send it
    // -setValue:forKey: at every save, or keep the answer unretained in a
    // static and write into an array inside it at the end of each level.
    // Nothing of that can be seen in a first session, where the key is not
    // there yet and the app makes its own NSMutableDictionary; the second
    // session read the file, was answered an immutable dictionary, and raised
    // at its first write -- at launch, for a guest that writes there then.
    //
    // Only what the file held. A value set during the session is the deep
    // immutable copy -ios32Storable:forKey: makes, as it was, and the
    // registered and the global domains are not this store's.
    _own = [[NSMutableSet alloc] init];
    NSData* bytes = _domain ? ios32DomainBytes(_domain)
                   : _path  ? [NSData dataWithContentsOfFile:_path]
                            : nil;
    if (_domain) _flushed = [bytes retain];
    if (_path && ios32PrefsOwnContainers()) {
        if (NSDictionary* had = ios32PlistDictionary(bytes, NSPropertyListMutableContainers)) {
            _store = [had mutableCopy];
            for (NSString* key in _store) {
                id value = _store[key];
                if ([value isKindOfClass:NSDictionary.class] ||
                    [value isKindOfClass:NSArray.class]) {
                    [_own addObject:key];
                }
            }
        }
    } else if (bytes) {
        _store = [ios32PlistDictionary(bytes, NSPropertyListImmutable) mutableCopy];
    }
    if (!_store) _store = [[NSMutableDictionary alloc] init];
    // Said out loud because it is the answer to "where did my save go": the
    // file is the only place this guest's settings are now, and a person who
    // has to find it should be able to read the path out of the log rather
    // than work it out.
    NSLog(@"ios32: %@ keeps its preferences in %@ (%lu key%s)",
          _identifier ?: @"the guest",
          _domain ? [@"the system's domain " stringByAppendingString:_domain]
                  : _path ?: @"memory alone",
          (unsigned long)_store.count, _store.count == 1 ? "" : "s");
    return self;
}

- (id)initWithUser:(NSString*)username { return [self init]; }

- (void)dealloc {
    [_path release];
    [_identifier release];
    [_domain release];
    [_store release];
    [_registered release];
    [_volatiles release];
    [_arguments release];
    [_own release];
    [_suites release];
    [_flushed release];
    [super dealloc];
}

// ------------------------------------------------------------------ reading
//
// The search list, in the order the header sets out: forced defaults, the
// command line, this app's own domain, the domains it added, everything shared
// between apps, and last the registered fallbacks.
//
// Two of those stay the host's on purpose. The argument domain is the
// launcher's command line -- `-AppleLanguages '(ja-JP)'` is how the guest's
// language is forced for a test, and it has to go on reaching the guest. And
// the global domain is the *device's* settings: AppleLocale, AppleKeyboards,
// NSTimeZone and the rest are not any app's to own, the guest is running on
// this device, and reading them is how an app of this era found out where it
// was. Only the app domain in the middle -- the one that was the collision --
// becomes the guest's own.
//
// AppleLanguages is not answered here at all, and deliberately: it is
// intercepted a layer above, in ObjCBridge::msgSend, where the same answer is
// given to -objectForKey:, -arrayForKey: and -stringArrayForKey: alike. That
// interception tests -isKindOfClass:NSUserDefaults, which is one more reason
// this class is a subclass and not a stand-in.
- (id)objectForKey:(NSString*)key {
    if (![key isKindOfClass:NSString.class]) return nil;
    // The launcher's own arguments, above everything: that is what an argument
    // domain is for.
    if (id from_args = _arguments[key]) return from_args;
    @synchronized(self) {
        if (id mine = _store[key]) return [[mine retain] autorelease];
    }
    for (Ios32UserDefaults* suite in [self ios32Suites]) {
        if (id theirs = [suite ios32Kept:key]) return theirs;
    }
    // Straight out of CoreFoundation rather than through
    // -persistentDomainForName:NSGlobalDomain, which builds the whole
    // dictionary to answer one key -- and a guest reading a default per frame
    // is an ordinary thing for a game of this age to do.
    if (CFPropertyListRef shared =
            CFPreferencesCopyAppValue((CFStringRef)key, kCFPreferencesAnyApplication)) {
        return [(id)shared autorelease];
    }
    @synchronized(_registered) {
        if (id fallback = _registered[key]) return [[fallback retain] autorelease];
    }
    return nil;
}

// What this store itself holds, and nothing else of the search list.
- (id)ios32Kept:(NSString*)key {
    @synchronized(self) { return [[_store[key] retain] autorelease]; }
}

- (NSArray*)ios32Suites {
    if (!_suites) return nil;
    @synchronized(self) { return _suites.count ? [[_suites copy] autorelease] : nil; }
}

// -stringForKey: converts a number and refuses anything else; the rest of the
// typed reads refuse anything that is not already the type asked for. All of
// it is the header's, said in code.
- (NSString*)stringForKey:(NSString*)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return nil;
}

- (NSArray*)arrayForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSArray.class] ? value : nil;
}

- (NSDictionary*)dictionaryForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (NSData*)dataForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSData.class] ? value : nil;
}

- (NSArray<NSString*>*)stringArrayForKey:(NSString*)key {
    NSArray* value = [self arrayForKey:key];
    for (id member in value) {
        if (![member isKindOfClass:NSString.class]) return nil;
    }
    return value;
}

// A string read as an integer the way CFPreferences read one on iOS 9: the
// whole of it, after any white space, an optional sign and digits to the end,
// or nothing -- 0. Measured on the iPhone 5 (fw.defaults.read.*): " 1" is 1,
// and "12abc", "1.9", "0x10", "YES" and "true" are all 0, where
// -[NSString integerValue] reads the 12 and the 1 off the front. And as a
// boolean: "YES" and "true" in any case, or the same digits with nothing
// before them and not 0; " 1", "1.9", "12abc", "y", "Y" and "T" are NO there,
// where -boolValue says YES to every one of them.
static bool ios32WholeInteger(NSString* s, bool space_first, long long* out) {
    const char* c = s.UTF8String;
    if (!c) return false;
    if (space_first) while (*c == ' ' || *c == '\t' || *c == '\n' || *c == '\r') ++c;
    const char* digits = c + (*c == '-' || *c == '+');
    if (!(*digits >= '0' && *digits <= '9')) return false;
    for (const char* d = digits; *d; ++d)
        if (!(*d >= '0' && *d <= '9')) return false;
    *out = strtoll(c, nullptr, 10);
    return true;
}

- (NSInteger)integerForKey:(NSString*)key {
    id value = [self objectForKey:key];
    // A number or a string, and nothing else; a boolean is an NSNumber here
    // and converts through the same path, which is what the header says.
    if ([value isKindOfClass:NSNumber.class]) return [value integerValue];
    long long whole = 0;
    if ([value isKindOfClass:NSString.class] && ios32WholeInteger(value, true, &whole))
        return static_cast<NSInteger>(whole);
    return 0;
}

- (float)floatForKey:(NSString*)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSNumber.class]) return [value floatValue];
    if ([value isKindOfClass:NSString.class]) return [value floatValue];
    return 0;
}

- (double)doubleForKey:(NSString*)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSNumber.class]) return [value doubleValue];
    if ([value isKindOfClass:NSString.class]) return [value doubleValue];
    return 0;
}

- (BOOL)boolForKey:(NSString*)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue];
    // Not -[NSString boolValue], which takes a leading Y, T or digit: see
    // ios32WholeInteger.
    if ([value isKindOfClass:NSString.class]) {
        NSString* text = (NSString*)value;
        if ([text caseInsensitiveCompare:@"YES"] == NSOrderedSame ||
            [text caseInsensitiveCompare:@"true"] == NSOrderedSame)
            return YES;
        long long whole = 0;
        return ios32WholeInteger(text, false, &whole) && whole != 0;
    }
    return NO;
}

- (NSURL*)URLForKey:(NSString*)key {
    id value = [self objectForKey:key];
    if ([value isKindOfClass:NSString.class]) {
        return [NSURL fileURLWithPath:[value stringByExpandingTildeInPath]];
    }
    if (![value isKindOfClass:NSData.class]) return nil;
    // What -setURL:forKey: wrote. Anything else that happens to be data
    // answers nil rather than raising: a guest reading the wrong key with the
    // wrong accessor is a guest that gets nothing, not a dead process.
    NSError* err = nil;
    NSURL* url = [NSKeyedUnarchiver unarchivedObjectOfClass:NSURL.class
                                                   fromData:value
                                                      error:&err];
    return url;
}

// ------------------------------------------------------------------ writing

// The value as a preference can hold it, or nil.
//
// A deep immutable copy, which is what storing a preference has always meant:
// the real one serialises through a property list, so a guest that keeps hold
// of the mutable array it just stored cannot change what is stored by mutating
// it afterwards. It is also the only honest test of whether the value can be
// written at all -- CFPropertyListCreateDeepCopy answers null for a value, or
// a key, that is not a property list.
//
// Foundation raises for one of those. This does not, and says so instead: the
// guest is already broken -- an app that shipped never stored one, because the
// real NSUserDefaults would have killed it on its first run -- and a line
// naming the key is worth more to whoever is reading the log than an exception
// nothing catches.
// Whether every object in this value is one, all the way down.
//
// CFPropertyListCreateDeepCopy walks what it is given and asks each object
// what type it is, which reads an isa -- and a guest can hand a preference
// anything at all. A guest can store a value whose insides were never
// Objective-C objects, and the walk faulted inside CF_IS_OBJC with no frame
// this side could name. Each pointer is read the careful way first, the way
// messageable() reads one; a collection is walked through the runtime, which
// hands back its elements without dereferencing them.
static bool ios32PlistSafe(id value, int depth) {
    if (!value || depth > 8) return false;
    const uintptr_t addr = reinterpret_cast<uintptr_t>(value);
    if (!(addr >> 63)) {  // a tagged pointer is an object by construction
        uintptr_t isa = 0;
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), static_cast<vm_address_t>(addr),
                              sizeof isa,
                              reinterpret_cast<vm_address_t>(&isa),
                              &got) != KERN_SUCCESS ||
            got != sizeof isa ||
            !ios32::ObjCBridge::isRegisteredClassAddress(classInIsa(isa))) {
            return false;
        }
    }
    return true;
}

// The same value with anything that is not an object left out.
//
// Rebuilt rather than refused: a guest that stores a dictionary with one bad
// entry has stored the rest of it too, and a preference that silently loses a
// key it could not hold is a far smaller failure than a launcher that is not
// running any more. A collection is rebuilt from its validated pieces; a leaf
// is itself.
static id ios32SanitisedPlist(id value, int depth, bool* dropped) {
    if (!ios32PlistSafe(value, depth)) {
        *dropped = true;
        return nil;
    }
    if (depth > 8) {
        *dropped = true;
        return nil;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray* out = [NSMutableArray array];
        for (id each in (NSArray*)value) {
            if (id kept = ios32SanitisedPlist(each, depth + 1, dropped)) {
                [out addObject:kept];
            }
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary* out = [NSMutableDictionary dictionary];
        NSDictionary* d = (NSDictionary*)value;
        for (id k in d) {
            id key = ios32SanitisedPlist(k, depth + 1, dropped);
            id kept = key ? ios32SanitisedPlist(d[k], depth + 1, dropped) : nil;
            if (key && kept) out[key] = kept;
        }
        return out;
    }
    return value;
}

// A value of the defaults' own with everything a property list cannot hold
// left out of it, or nil when the value itself is such a thing.
//
// A container the guest writes into is the guest's to fill, and nothing
// stands between it and a value no preference can hold -- an NSNull, an
// object of its own. On the way in such a value is refused with the key it
// was for (-ios32Storable:forKey:); here it is already inside, and one of
// them would make the whole file unwritable: every setting of the guest's
// lost for one that could not be kept. So the file gets the rest.
static id ios32PlistOnly(id value, int depth, bool* dropped) {
    if (depth > 64 || !ios32PlistSafe(value, 0)) {
        *dropped = true;
        return nil;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray* out = [NSMutableArray array];
        for (id each in (NSArray*)value) {
            if (id kept = ios32PlistOnly(each, depth + 1, dropped)) [out addObject:kept];
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary* out = [NSMutableDictionary dictionary];
        NSDictionary* d = (NSDictionary*)value;
        for (id k in d) {
            id kept = [k isKindOfClass:NSString.class]
                          ? ios32PlistOnly(d[k], depth + 1, dropped) : nil;
            if (kept) out[k] = kept;
            else *dropped = true;
        }
        return out;
    }
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] ||
        [value isKindOfClass:NSData.class] || [value isKindOfClass:NSDate.class]) {
        return value;
    }
    *dropped = true;
    return nil;
}

- (id)ios32Storable:(id)value forKey:(NSString*)key {
    if (value) {
        bool dropped = false;
        id safe = ios32SanitisedPlist(value, 0, &dropped);
        if (dropped) {
            NSLog(@"ios32: part of what %@ was set to was not made of objects "
                  @"and was left out",
                  key);
        }
        if (!safe) return nil;
        value = safe;
    }
    CFPropertyListRef copied = CFPropertyListCreateDeepCopy(
        nullptr, (CFPropertyListRef)value, kCFPropertyListImmutable);
    if (copied) return [(id)copied autorelease];
    // Naming the class is safe here and would not be a line earlier:
    // CFPropertyListCreateDeepCopy has already asked this object what type it
    // is, so its isa has been read once before this reads it again.
    NSLog(@"ios32: a %s is not something a preference can hold; %@ is unchanged",
          object_getClassName(value), key);
    return nil;
}

- (void)setObject:(id)value forKey:(NSString*)key {
    if (![key isKindOfClass:NSString.class]) return;
    if (!value) {
        [self removeObjectForKey:key];
        return;
    }
    // The defaults' own container, handed back: the guest wrote into what
    // -objectForKey: answered it and now says so. The object stays the one
    // stored -- a guest that kept it unretained would be left holding a freed
    // one if a copy took its place -- and the file is written with what is in
    // it now. The comparison below would always find it equal to itself and
    // write nothing.
    bool own = false;
    @synchronized(self) { own = value == _store[key] && [_own containsObject:key]; }
    if (own) {
        [self ios32OwnChanged];
        return;
    }
    id stored = [self ios32Storable:value forKey:key];
    if (!stored) return;
    @synchronized(self) {
        // Writing the same value again is what a game does every frame it
        // touches a setting, and the file write below is not free. isEqual: on
        // a property list is a comparison of what is in it.
        if ([_store[key] isEqual:stored]) return;
        _store[key] = stored;
        [_own removeObject:key];
    }
    [self ios32Changed];
}

- (void)removeObjectForKey:(NSString*)key {
    if (![key isKindOfClass:NSString.class]) return;
    @synchronized(self) {
        if (!_store[key]) return;
        [_store removeObjectForKey:key];
        [_own removeObject:key];
    }
    [self ios32Changed];
}

- (void)setInteger:(NSInteger)value forKey:(NSString*)key {
    [self setObject:@(value) forKey:key];
}

// What a float read back from the preferences is depends on the SDK the app
// was linked against, measured on the iPhone 5 on iOS 9 (fw.defaults.setters,
// the same build linked four ways): for 9.0 the value comes back through the
// preferences' serialisation, a double, objCType "d"; for 3.1, 6.1 and 7.1 it
// is the number that was set, "f". The value is the float's either way. An
// SDK between 7.1 and 9.0 was not measured and is taken as the older; a
// bundle that names none is older than both (guestLinkedSdkTold).
- (void)setFloat:(float)value forKey:(NSString*)key {
    if (ios32::guestLinkedSdkTold() >= 9.0) [self setObject:@(static_cast<double>(value)) forKey:key];
    else [self setObject:@(value) forKey:key];
}

- (void)setDouble:(double)value forKey:(NSString*)key {
    [self setObject:@(value) forKey:key];
}

- (void)setBool:(BOOL)value forKey:(NSString*)key {
    [self setObject:@(value ? YES : NO) forKey:key];
}

- (void)setURL:(NSURL*)url forKey:(NSString*)key {
    if (!url) {
        [self removeObjectForKey:key];
        return;
    }
    // A file URL is its path, with the home written as a tilde: iOS 9 stored
    // file:///tmp/devprobe as the string "/tmp/devprobe" (fw.defaults.setters),
    // which -URLForKey: reads back as a file URL and -stringForKey: as the
    // path. Read back, it is the path object itself -- an NSPathStore2 -- for
    // an app linked before SDK 9.0 and a string of its own for one linked on
    // it, as a float is the float or a double (-setFloat:forKey:).
    if (url.isFileURL && url.path.length) {
        NSString* path = url.path.stringByAbbreviatingWithTildeInPath;
        if (ios32::guestLinkedSdkTold() >= 9.0) path = [NSString stringWithString:path];
        [self setObject:path forKey:key];
        return;
    }
    // Archived, which is what the header says -setURL:forKey: does and what
    // -URLForKey: above reads back. Secure coding is not asked for: the
    // archive is this process's own and the reader is four lines up.
    NSError* err = nil;
    NSData* data = [NSKeyedArchiver archivedDataWithRootObject:url
                                        requiringSecureCoding:NO
                                                        error:&err];
    if (!data) {
        NSLog(@"ios32: %@ could not be stored under %@ (%@)", url, key,
              err.localizedDescription);
        return;
    }
    [self setObject:data forKey:key];
}

// ---------------------------------------------------------------- the domains

- (void)registerDefaults:(NSDictionary*)registration {
    if (![registration isKindOfClass:NSDictionary.class]) return;
    @synchronized(_registered) { [_registered addEntriesFromDictionary:registration]; }
}

// "Inserts the specified domain name into the receiver's search list", after the
// receiver's own store and before what every app shares.
- (void)addSuiteNamed:(NSString*)suite {
    if (!ios32SuitePath(suite)) return;
    Ios32UserDefaults* its = [[[Ios32UserDefaults alloc] initWithSuiteName:suite] autorelease];
    if (its == self) return;
    @synchronized(self) {
        if (!_suites) _suites = [[NSMutableArray alloc] init];
        if (![_suites containsObject:its]) [_suites addObject:its];
    }
}

- (void)removeSuiteNamed:(NSString*)suite {
    NSString* const place = ios32SuitePath(suite);
    @synchronized(self) {
        for (Ios32UserDefaults* its in [self ios32Suites])
            if ([its->_path isEqualToString:place]) [_suites removeObject:its];
    }
}

- (NSDictionary*)dictionaryRepresentation {
    // "A composite snapshot of the values in the receiver's search list", so
    // it is built in the same order -objectForKey: searches, lowest first.
    NSMutableDictionary* out = [NSMutableDictionary dictionary];
    @synchronized(_registered) { [out addEntriesFromDictionary:_registered]; }
    if (NSDictionary* shared =
            [NSUserDefaults.standardUserDefaults persistentDomainForName:NSGlobalDomain]) {
        [out addEntriesFromDictionary:shared];
    }
    for (Ios32UserDefaults* suite in [self ios32Suites].reverseObjectEnumerator) {
        @synchronized(suite) { [out addEntriesFromDictionary:suite->_store]; }
    }
    @synchronized(self) { [out addEntriesFromDictionary:_store]; }
    if (_arguments) [out addEntriesFromDictionary:_arguments];
    // The mutable one, as it is. The header says NSDictionary, and what the
    // era's Foundation handed back was the dictionary CFPreferences had just
    // filled from the search list: a mutable one, the caller's own. A guest
    // counts on it without knowing: one archives this answer to a file with
    // NSKeyedArchiver, reads the file back and sends the result
    // -setValue:forKey:, and an archive records which of the two classes it
    // was given. An immutable copy here came back from that file immutable,
    // and the send raised. A snapshot either way: a write into it is not a
    // write to the preferences.
    return out;
}

- (NSArray<NSString*>*)volatileDomainNames {
    NSMutableArray* names =
        [NSMutableArray arrayWithObjects:NSArgumentDomain, NSRegistrationDomain, nil];
    @synchronized(self) { [names addObjectsFromArray:_volatiles.allKeys]; }
    return names;
}

- (NSDictionary*)volatileDomainForName:(NSString*)domain {
    if ([domain isEqualToString:NSRegistrationDomain]) {
        @synchronized(_registered) { return [[_registered copy] autorelease]; }
    }
    if ([domain isEqualToString:NSArgumentDomain]) return _arguments;
    @synchronized(self) { return [[_volatiles[domain] retain] autorelease]; }
}

- (void)setVolatileDomain:(NSDictionary*)domain forName:(NSString*)name {
    if (![domain isKindOfClass:NSDictionary.class] || !name.length) return;
    if ([name isEqualToString:NSRegistrationDomain]) {
        @synchronized(_registered) {
            [_registered removeAllObjects];
            [_registered addEntriesFromDictionary:domain];
        }
        return;
    }
    @synchronized(self) { _volatiles[name] = [[domain copy] autorelease]; }
}

- (void)removeVolatileDomainForName:(NSString*)name {
    @synchronized(self) { [_volatiles removeObjectForKey:name]; }
}

- (NSArray*)persistentDomainNames {
    // The guest's own, and the one shared with every app. Deprecated since
    // iOS 7 and "incomplete" by the header's own admission, which is exactly
    // what this is.
    return _identifier ? @[ _identifier, NSGlobalDomain ] : @[ NSGlobalDomain ];
}

- (NSDictionary*)persistentDomainForName:(NSString*)domain {
    if (_identifier && [domain isEqualToString:_identifier]) {
        @synchronized(self) { return [[_store copy] autorelease]; }
    }
    // Anything else is somebody else's, and the only somebody else here is the
    // device. The host's own domain is deliberately not reachable: naming it
    // is how a guest would get back into the shared plist this class exists to
    // get it out of.
    if ([domain isEqualToString:NSGlobalDomain]) {
        return [NSUserDefaults.standardUserDefaults persistentDomainForName:domain];
    }
    return nil;
}

- (void)setPersistentDomain:(NSDictionary*)domain forName:(NSString*)name {
    if (_identifier && ![name isEqualToString:_identifier]) {
        NSLog(@"ios32: the guest tried to write the %@ preference domain, which is "
               "not its own",
              name);
        return;
    }
    if (![domain isKindOfClass:NSDictionary.class]) return;
    // Built beside the store and swapped in, rather than emptied and refilled
    // key by key: "replaces all values" is one change, and a store that is
    // briefly empty is one a reader on another thread can see empty. Each
    // value goes through the same copy and the same property-list check every
    // other write gets.
    NSMutableDictionary* replacement = [NSMutableDictionary dictionary];
    for (id key in domain) {
        if (![key isKindOfClass:NSString.class]) continue;
        if (id stored = [self ios32Storable:domain[key] forKey:key]) {
            replacement[key] = stored;
        }
    }
    @synchronized(self) {
        if ([_store isEqualToDictionary:replacement]) return;
        [_store setDictionary:replacement];
        [_own removeAllObjects];
    }
    [self ios32Changed];
}

- (void)removePersistentDomainForName:(NSString*)name {
    if (_identifier && ![name isEqualToString:_identifier]) return;
    @synchronized(self) {
        if (!_store.count) return;
        [_store removeAllObjects];
        [_own removeAllObjects];
    }
    [self ios32Changed];
}

- (BOOL)synchronize {
    // Everything is already on disk; see -ios32Changed. Kept as a real write
    // anyway, because it costs nothing and because an app of this era calls
    // this at the moment it thinks its save is safe -- which is the moment to
    // be sure. The header has it read, too, what changed on the other side.
    [self ios32Flush];
    [self ios32TakeWhatOthersChanged];
    for (Ios32UserDefaults* suite in [self ios32Suites]) [suite ios32TakeWhatOthersChanged];
    return YES;
}

// Managed preferences are a configuration profile's, and there is no profile
// here that could speak for a guest. Both spellings answer the same NO the
// real one answers on a phone nobody has enrolled.
- (BOOL)objectIsForcedForKey:(NSString*)key { return NO; }
- (BOOL)objectIsForcedForKey:(NSString*)key inDomain:(NSString*)domain { return NO; }

// Key-value coding against a preference name, which Foundation answers for on
// a real NSUserDefaults -- [defaults valueForKey:@"highScore"] returns the
// default rather than raising for an undefined key. Routed to the primitives
// so that it goes on meaning that here; NSObject's own would go looking for an
// accessor and raise NSUndefinedKeyException when it found none.
- (id)valueForKey:(NSString*)key { return [self objectForKey:key]; }
- (void)setValue:(id)value forKey:(NSString*)key { [self setObject:value forKey:key]; }

// ---------------------------------------------------------------- persisting

// A change, written through and announced.
//
// Written through on every change rather than batched or left to
// -synchronize, which is what a modern app would do. A guest here is stopped
// from outside -- the person taps back to the app list, the launcher takes the
// session down, the process is killed while it is in the background -- and
// none of those gives the guest a moment to save. An app of this era calls
// -synchronize when it feels like it and plenty never call it at all, since it
// stopped being necessary in 2016 and the habit went with it. So the file is
// the model: the cost is one small plist per change, and a change that writes
// the same bytes has already been turned away in -setObject:forKey:.
- (void)ios32Changed {
    [self ios32Flush];
    // The notification a guest may be watching for. Foundation posts it for
    // any change made inside the process, which is every change there can be
    // here.
    [NSNotificationCenter.defaultCenter
        postNotificationName:NSUserDefaultsDidChangeNotification
                      object:self];
}

// The store as the bytes of its file, or nil with the reason in `err`.
- (NSData*)ios32Serialised:(NSError**)err {
    NSMutableDictionary* snapshot = nil;
    NSSet* own = nil;
    @synchronized(self) {
        snapshot = [[_store mutableCopy] autorelease];
        own = [[_own copy] autorelease];
    }
    // Binary, which is what a preference plist is on a phone: a person copying
    // the file off this device and onto another, or bringing one the other
    // way, should find the same kind of file at both ends. Reading takes
    // either, so an XML one typed by hand still loads.
    //
    // The containers that are the defaults' own are the guest's to write
    // into, on any thread and at any moment, this one included: a collection
    // changed while it is being walked raises, and that is a write that did
    // not happen rather than a guest that stops.
    @try {
        NSData* data = [NSPropertyListSerialization
            dataWithPropertyList:snapshot
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:err];
        if (data || !own.count) return data;
        // Something in one of them is not a property list. Each is written
        // without what it cannot hold; see ios32PlistOnly.
        for (NSString* key in own) {
            bool dropped = false;
            id kept = ios32PlistOnly(snapshot[key], 0, &dropped);
            if (kept) snapshot[key] = kept;
            else [snapshot removeObjectForKey:key];
            if (dropped) {
                NSLog(@"ios32: part of what the guest put into %@ is not something a "
                      @"preference can hold and is left out of the file",
                      key);
            }
        }
        return [NSPropertyListSerialization
            dataWithPropertyList:snapshot
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:err];
    } @catch (NSException* e) {
        NSLog(@"ios32: the guest's preferences changed while they were being "
              @"written (%@)",
              ios32::exceptionForTheLog(e));
        return nil;
    }
}

- (void)ios32Write:(NSData*)data error:(NSError*)err {
    if (data && _domain) {
        [self ios32Send:data];
        return;
    }
    if (data && [data writeToFile:_path options:NSDataWritingAtomic error:&err]) {
        @synchronized(self) {
            [_flushed autorelease];
            _flushed = [data retain];
        }
        return;
    }
    NSLog(@"ios32: could not write %@ (%@); this guest's settings are only in "
           "memory",
          _path, err.localizedDescription);
}

// The keys of `data` that are not as the domain is known to have them, and
// those it is known to have and `data` has not, sent to the preferences
// daemon in one message. Written out before this returns, for a guest that
// ends the process right after it saved.
- (void)ios32Send:(NSData*)data {
    @synchronized(self) {
        NSDictionary* had = ios32PlistDictionary(_flushed, NSPropertyListImmutable);
        NSDictionary* now = ios32PlistDictionary(data, NSPropertyListImmutable);
        NSMutableDictionary* set = [NSMutableDictionary dictionary];
        for (NSString* key in now) {
            if (![now[key] isEqual:had[key]]) set[key] = now[key];
        }
        NSMutableArray* gone = [NSMutableArray array];
        for (NSString* key in had) {
            if (!now[key]) [gone addObject:key];
        }
        [_flushed autorelease];
        _flushed = [data retain];
        if (!set.count && !gone.count) return;
        CFPreferencesSetMultiple((CFDictionaryRef)set, (CFArrayRef)gone, (CFStringRef)_domain,
                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (CFPreferencesSynchronize((CFStringRef)_domain, kCFPreferencesCurrentUser,
                                     kCFPreferencesAnyHost))
            return;
    }
    NSLog(@"ios32: the system did not write the %@ preferences out", _domain);
}

// What somebody other than the guest changed in its domain: the Settings app
// while the guest was in the background, or a framework in this process.
//
// A key the guest itself has changed since is the guest's: what is not as it
// was last sent has a message to the daemon coming.
- (void)ios32TakeWhatOthersChanged {
    if (!_domain) return;
    bool took = false;
    NSData* held = ios32DomainBytes(_domain);
    NSError* err = nil;
    NSData* mine = [self ios32Serialised:&err];
    @synchronized(self) {
        NSDictionary* before = ios32PlistDictionary(_flushed, NSPropertyListImmutable);
        // Its containers are the defaults' own, as one read at the start is.
        NSDictionary* after = ios32PlistDictionary(
            held, ios32PrefsOwnContainers() ? NSPropertyListMutableContainers
                                            : NSPropertyListImmutable);
        if (!after || [after isEqual:before]) return;
        NSDictionary* guests = ios32PlistDictionary(mine, NSPropertyListImmutable);
        NSMutableSet* keys = [NSMutableSet setWithArray:before.allKeys ?: @[]];
        [keys addObjectsFromArray:after.allKeys];
        NSMutableDictionary* known = [[before mutableCopy] autorelease]
                                         ?: [NSMutableDictionary dictionary];
        for (NSString* key in keys) {
            id value = after[key];
            if (value == before[key] || [value isEqual:before[key]]) continue;
            known[key] = value;
            if (guests[key] != before[key] && ![guests[key] isEqual:before[key]]) continue;
            took = true;
            // Kept a while: a guest may hold what it was answered unretained.
            [[_store[key] retain] autorelease];
            _store[key] = value;
            const bool own = ios32PrefsOwnContainers() &&
                             ([value isKindOfClass:NSDictionary.class] ||
                              [value isKindOfClass:NSArray.class]);
            if (own) [_own addObject:key];
            else [_own removeObject:key];
        }
        NSData* bytes = [NSPropertyListSerialization
            dataWithPropertyList:known
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:nullptr];
        [_flushed autorelease];
        _flushed = [bytes retain];
    }
    if (!took) return;
    NSLog(@"ios32: %@'s preferences were changed outside it, and are taken over", _identifier);
    [NSNotificationCenter.defaultCenter
        postNotificationName:NSUserDefaultsDidChangeNotification
                      object:self];
}

- (void)ios32Flush {
    if (!_path) return;
    NSError* err = nil;
    NSData* data = [self ios32Serialised:&err];
    [self ios32Write:data error:err];
}

// One of the defaults' own containers was handed back to -setObject:forKey:.
//
// What is in it is the guest's doing and was never shown to this side, so
// whether it changed is read off the file's bytes: the same bytes as the last
// write are a game setting, every frame, the object it was given, and neither
// a file write nor a change to announce.
- (void)ios32OwnChanged {
    if (_path) {
        NSError* err = nil;
        NSData* data = [self ios32Serialised:&err];
        @synchronized(self) {
            if (data && [_flushed isEqualToData:data]) return;
        }
        [self ios32Write:data error:err];
    }
    [NSNotificationCenter.defaultCenter
        postNotificationName:NSUserDefaultsDidChangeNotification
                      object:self];
}

@end

// See standins_webview.mm. An app gave its pages a user agent by registering one
// under this name before it made a view. Only registering did it: WebKit looks in a
// domain of its own, whose list ends in what is registered and holds nothing an app
// has set (tools/devprobe, fw_web_agent).
static NSString* Ios32RegisteredUserAgent() {
    NSUserDefaults* const its = g_guest_prefs_path ? [Ios32UserDefaults standardUserDefaults]
                                                   : NSUserDefaults.standardUserDefaults;
    NSString* const agent = [its volatileDomainForName:NSRegistrationDomain][@"UserAgent"];
    return [agent isKindOfClass:NSString.class] && agent.length ? agent : nil;
}

// NSUbiquitousKeyValueStore, kept in the guest's own container.
//
// The class is iCloud's key-value store, and Foundation's own here belongs to
// a process with no iCloud entitlement: every write is dropped,
// -dictionaryRepresentation answers nil and every read answers nothing. That
// is not what an app found on a device. There the store was a file in the
// app's container -- Library/SyncedPreferences/<bundle id>.plist -- that
// iCloud synchronised when there was an account and that went on being a
// file when there was none: the header says as much, "changes are saved to
// the device even without an account", and -dictionaryRepresentation is
// declared nonnull.
//
// An app that keeps its settings there therefore reads back what it wrote,
// account or no account, and is written to rely on it. A preferences plugin
// can answer "has this key?" with
// [[[store dictionaryRepresentation] allKeys] containsObject:key], write its
// defaults for every key it does not have, and read them back: with nil for
// the representation and nothing for the read-back, the first screen that
// uses a setting takes the count of a null list.
//
// So this is the device with no account signed in: a dictionary, the file it
// was on a device, and no notification ever --
// NSUbiquitousKeyValueStoreDidChangeExternallyNotification is for a change
// that arrived from the server, the account or the quota, and none of those
// exist here.
//
// Not a subclass of Foundation's, unlike Ios32UserDefaults: the whole of the
// header is the twenty methods below, and its initialiser starts the
// machinery that looks for an account.
@interface Ios32UbiquitousKeyValueStore : NSObject {
    // The plist, or nil for a store that is memory alone. Held per instance,
    // for the reason Ios32UserDefaults holds its own: a store a stopped guest
    // still holds goes on meaning that guest's file.
    NSString* _path;
    NSMutableDictionary* _store;
}
- (instancetype)initWithStoreFile:(NSString*)path;
- (void)ios32Flush;
@end

// This session's file, or nil when the guest has no container of its own --
// the macOS harness, or an iOS container that could not be made. The class
// is substituted either way, unlike the preferences: what it replaces keeps
// nothing at all, so a store that lasts as long as the process is already
// more than the guest had.
static NSString* g_guest_kvs_path = nil;
static Ios32UbiquitousKeyValueStore* g_guest_kvs = nil;

// Points the class at this guest's file, or at none. The last guest's store
// is forgotten rather than released; see Ios32SetGuestPreferences.
static void Ios32SetGuestKeyValueStoreFile(NSString* path) {
    [g_guest_kvs_path release];
    g_guest_kvs_path = path.length ? [path copy] : nil;
    g_guest_kvs = nil;
}

@implementation Ios32UbiquitousKeyValueStore

// Built on the first ask, so that a guest that never mentions the store has
// no file made for it.
+ (instancetype)defaultStore {
    @synchronized(Ios32UbiquitousKeyValueStore.class) {
        if (!g_guest_kvs) {
            g_guest_kvs = [[Ios32UbiquitousKeyValueStore alloc] initWithStoreFile:g_guest_kvs_path];
        }
        return g_guest_kvs;
    }
}

- (instancetype)init { return [self initWithStoreFile:g_guest_kvs_path]; }

- (instancetype)initWithStoreFile:(NSString*)path {
    if (!(self = [super init])) return nil;
    _path = [path copy];
    NSDictionary* had = _path ? [NSDictionary dictionaryWithContentsOfFile:_path] : nil;
    _store = had ? [had mutableCopy] : [[NSMutableDictionary alloc] init];
    NSLog(@"ios32: the guest's iCloud key-value store is %@ (%lu key%s); there is no "
          @"account, so it stays on this device",
          _path ?: @"memory alone", (unsigned long)_store.count,
          _store.count == 1 ? "" : "s");
    return self;
}

- (void)dealloc {
    [_path release];
    [_store release];
    [super dealloc];
}

// ------------------------------------------------------------------ reading

- (id)objectForKey:(NSString*)key {
    if (![key isKindOfClass:NSString.class]) return nil;
    @synchronized(self) { return [[_store[key] retain] autorelease]; }
}

// Each typed read answers nil, or zero, for a value that is not of its type;
// that is the header's.
- (NSString*)stringForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

- (NSArray*)arrayForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSArray.class] ? value : nil;
}

- (NSDictionary*)dictionaryForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (NSData*)dataForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSData.class] ? value : nil;
}

- (long long)longLongForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSNumber.class] ? [value longLongValue] : 0;
}

- (double)doubleForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
}

- (BOOL)boolForKey:(NSString*)key {
    id value = [self objectForKey:key];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

// The whole store, and never nil: an empty store is an empty dictionary.
- (NSDictionary<NSString*, id>*)dictionaryRepresentation {
    @synchronized(self) { return [NSDictionary dictionaryWithDictionary:_store]; }
}

// ------------------------------------------------------------------ writing

// A value is kept as a property list holds it -- a deep immutable copy, with
// anything that is not an object left out -- for the reasons the preferences
// give; see ios32SanitisedPlist. The device's limits of 1024 keys and a
// megabyte are not kept: what they produced was a notification from the
// server's side of the store, and there is none.
- (void)setObject:(id)value forKey:(NSString*)key {
    if (![key isKindOfClass:NSString.class]) return;
    if (!value) {
        [self removeObjectForKey:key];
        return;
    }
    bool dropped = false;
    id safe = ios32SanitisedPlist(value, 0, &dropped);
    if (dropped) {
        NSLog(@"ios32: part of what the key-value store's %@ was set to was not made "
              @"of objects and was left out",
              key);
    }
    CFPropertyListRef copied =
        safe ? CFPropertyListCreateDeepCopy(nullptr, (CFPropertyListRef)safe,
                                            kCFPropertyListImmutable)
             : nullptr;
    if (!copied) {
        NSLog(@"ios32: the key-value store cannot hold what %@ was set to; it is unchanged",
              key);
        return;
    }
    id stored = [(id)copied autorelease];
    @synchronized(self) {
        if ([_store[key] isEqual:stored]) return;
        _store[key] = stored;
    }
    [self ios32Flush];
}

- (void)removeObjectForKey:(NSString*)key {
    if (![key isKindOfClass:NSString.class]) return;
    @synchronized(self) {
        if (!_store[key]) return;
        [_store removeObjectForKey:key];
    }
    [self ios32Flush];
}

- (void)setString:(NSString*)value forKey:(NSString*)key { [self setObject:value forKey:key]; }
- (void)setData:(NSData*)value forKey:(NSString*)key { [self setObject:value forKey:key]; }
- (void)setArray:(NSArray*)value forKey:(NSString*)key { [self setObject:value forKey:key]; }
- (void)setDictionary:(NSDictionary*)value forKey:(NSString*)key {
    [self setObject:value forKey:key];
}
- (void)setLongLong:(long long)value forKey:(NSString*)key {
    [self setObject:@(value) forKey:key];
}
- (void)setDouble:(double)value forKey:(NSString*)key { [self setObject:@(value) forKey:key]; }
- (void)setBool:(BOOL)value forKey:(NSString*)key {
    [self setObject:@(value ? YES : NO) forKey:key];
}

// YES: the header's answer for "the in-memory and on-disk stores are in
// step", which is all it ever promised; the upload it also asked for has
// nowhere to go.
- (BOOL)synchronize {
    [self ios32Flush];
    return YES;
}

// Key-value coding against a key of the store, as for the preferences.
- (id)valueForKey:(NSString*)key { return [self objectForKey:key]; }
- (void)setValue:(id)value forKey:(NSString*)key { [self setObject:value forKey:key]; }

// ---------------------------------------------------------------- persisting

// Written through on every change, as the preferences are and for the same
// reason: a guest is stopped from outside, with no moment to save. The
// directory is made at the first write rather than with the container, so
// that only a guest that uses the store has one.
- (void)ios32Flush {
    if (!_path) return;
    NSDictionary* snapshot = nil;
    @synchronized(self) { snapshot = [[_store copy] autorelease]; }
    NSError* err = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:_path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSData* data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data || ![data writeToFile:_path options:NSDataWritingAtomic error:&err]) {
        NSLog(@"ios32: could not write %@ (%@); this guest's key-value store is only in "
              @"memory",
              _path, err.localizedDescription);
    }
}

@end

// See the header.
void ios32::ObjCBridge::setGuestKeyValueStoreFile(const std::string& path) {
    Ios32SetGuestKeyValueStoreFile(path.empty() ? nil : @(path.c_str()));
}

// See the header.
void ios32::ObjCBridge::setGuestPreferencesFile(const std::string& identifier,
                                                const std::string& library,
                                                const std::string& domain) {
    Ios32SetGuestPreferences(identifier.empty() ? nil : @(identifier.c_str()),
                             library.empty() ? nil : @(library.c_str()),
                             domain.empty() ? nil : @(domain.c_str()));
}

// See the header.
void ios32::ObjCBridge::takePreferencesOthersChanged() {
    NSArray* stores = nil;
    @synchronized(Ios32UserDefaults.class) { stores = [g_guest_stores.allValues retain]; }
    for (Ios32UserDefaults* store in stores) [store ios32TakeWhatOthersChanged];
    [stores release];
}

// Who the guest is, asked in Objective-C.
//
// +[NSProcessInfo processInfo] is the same question getprogname answers, and
// it was answered the same wrong way: -processName said `ios32`, -hostName
// said what this computer is called, -environment handed over the person's
// login session and -arguments the launcher's own command line. Fourteen of
// the staged apps import the class and ask for one of those four.
//
// What it costs to get wrong is not cosmetic, and getprogname is the proof:
// a third-party SDK's licence can be signed for the app's process name, the SDK
// compares that against the name the process reports, and the mismatch stops
// the guest while it is loading with nothing written anywhere to say why. An
// app that asked through this class instead would fail in exactly the same
// way.
//
// A subclass, and every method that carries an identity is overridden here;
// everything else -- the processor count, the memory, the uptime, the unique
// string, which carry none -- is NSProcessInfo's own and runs against this
// instance unchanged. That was checked rather than assumed: an instance made
// with +alloc/-init answers all of them, even though the shared one is really
// an _NSSwiftProcessInfo.
@interface Ios32ProcessInfo : NSProcessInfo {
    NSString* _name;
}
@end

@implementation Ios32ProcessInfo

// One per process, like the real one. Not per guest: the name it answers is
// read when it is asked rather than when it is made, so the same object tells
// the second guest the second guest's name.
+ (NSProcessInfo*)processInfo {
    static Ios32ProcessInfo* shared = nil;
    if (!shared) shared = [[Ios32ProcessInfo alloc] init];
    return shared;
}

- (NSString*)processName {
    if (_name) return _name;
    ios32::ObjCBridge* b = ios32::ObjCBridge::live();
    return b ? @(b->guestProcessName().c_str()) : [super processName];
}

// The header says this is settable and warns against it. A guest that sets it
// is answered with what it set, which is what the real one does.
- (void)setProcessName:(NSString*)name {
    [_name release];
    _name = [name copy];
}

// The machine's name. See _gethostname in libc_bridge.mm, which answers the
// same word out of the same constant: what this really is, is somebody's Mac.
- (NSString*)hostName { return @(ios32::kGuestHostname); }

// An activity begun without saying why. iOS 7 took a nil reason; this
// Foundation raises "Cannot begin activity without reason string or empty
// reason string", and a lifecycle handler that begins one so loses every
// callback after the first to it. The guest's own name stands in for the
// reason.
- (id<NSObject>)beginActivityWithOptions:(NSActivityOptions)options reason:(NSString*)reason {
    if (![reason isKindOfClass:[NSString class]] || reason.length == 0) {
        reason = [self processName];
        if (reason.length == 0) reason = @"guest";
    }
    return [super beginActivityWithOptions:options reason:reason];
}

// The hardware, which sysctl has answered as a phone's for a long time and
// this answered as this machine's: twelve cores and twenty-four gigabytes to
// an app that had just been told, through hw.ncpu, that it had two and one.
// Four of the staged apps read the count -- it is how a game of this era
// decides whether to thread its loading -- and the pair of answers is the one
// state no device is in.
- (NSUInteger)processorCount { return ios32::kGuestCpuCount; }
- (NSUInteger)activeProcessorCount { return ios32::kGuestCpuCount; }
- (unsigned long long)physicalMemory { return ios32::kGuestMemoryBytes; }

// The environment a phone would have given it; see
// ObjCBridge::guestEnvironment, which getenv and `environ` answer out of too.
- (NSDictionary<NSString*, NSString*>*)environment {
    ios32::ObjCBridge* b = ios32::ObjCBridge::live();
    if (!b) return [super environment];
    NSMutableDictionary* out = [NSMutableDictionary dictionary];
    for (const auto& [name, value] : b->guestEnvironment()) {
        out[@(name.c_str())] = @(value.c_str());
    }
    return out;
}

// What launchd hands an app on a phone: its own path, and nothing after it.
// The launcher's arguments are the launcher's.
- (NSArray<NSString*>*)arguments {
    ios32::ObjCBridge* b = ios32::ObjCBridge::live();
    if (!b) return [super arguments];
    return @[ @(b->guestExecutablePath().c_str()) ];
}

// The system the guest is told it is on, which is UIDevice.systemVersion's
// answer and has to be the same one: an app that reads 4.3 from one and 26.6
// from the other has been told something no device has ever been. Only when
// something has set it -- IOS32_OSVERSION, a per-app setting, or a guest built
// before iOS 10 (ObjCBridge::eraSystemVersion) -- does this differ from the
// host's.
//
// With the build after it, as a device says it -- "Version 9.0.2 (Build
// 13A452)" -- where the version has a row (see guestReleaseFor), and the
// version alone where it has none.
- (NSString*)operatingSystemVersionString {
    const char* forced = ios32::systemVersionOverride();
    if (!forced) return [super operatingSystemVersionString];
    if (const ios32::GuestRelease* r = ios32::guestReleaseFor(forced))
        return [NSString stringWithFormat:@"Version %s (Build %s)", forced, r->build];
    return [NSString stringWithFormat:@"Version %s", forced];
}

- (NSOperatingSystemVersion)operatingSystemVersion {
    const char* forced = ios32::systemVersionOverride();
    if (!forced) return [super operatingSystemVersion];
    NSOperatingSystemVersion v = {0, 0, 0};
    NSArray<NSString*>* parts = [@(forced) componentsSeparatedByString:@"."];
    if (parts.count > 0) v.majorVersion = parts[0].integerValue;
    if (parts.count > 1) v.minorVersion = parts[1].integerValue;
    if (parts.count > 2) v.patchVersion = parts[2].integerValue;
    return v;
}

- (BOOL)isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion)want {
    const NSOperatingSystemVersion have = self.operatingSystemVersion;
    if (have.majorVersion != want.majorVersion)
        return have.majorVersion > want.majorVersion;
    if (have.minorVersion != want.minorVersion)
        return have.minorVersion > want.minorVersion;
    return have.patchVersion >= want.patchVersion;
}

@end

// The other door into the store, opened.
//
// The note above -- "left alone because no app here uses it" -- stopped being
// true: one imports _CFPreferencesCopyAppValue, _CFPreferencesSetAppValue and
// _CFPreferencesAppSynchronize, and until the shims in cg_bridge.mm went in
// every one of them was answered by the real function, which acts on the
// process, and the process is the launcher. The symptom the note predicted is
// the symptom it has: keys in the launcher's plist instead of the guest's, a
// read that finds what another guest wrote, and a delete of the app that leaves
// both behind.
//
// These two are what those shims ask. Kept here rather than there because the
// object and the identifier are this file's, and because the search list they
// go through has to be the one -objectForKey: walks: the App family and
// NSUserDefaults are documented as the same store, so they must not become two.
namespace ios32 {

void* ObjCBridge::guestDefaults() {
    if (!Ios32GuestPreferencesAvailable()) return nullptr;
    return (void*)[Ios32UserDefaults standardUserDefaults];
}

// Whether a CFPreferences applicationID names the guest's own domain.
//
// Null and kCFPreferencesCurrentApplication both mean "whoever is asking",
// which here is the guest. Its own identifier means the same thing said the
// long way, and a guest that got it from CFBundleGetIdentifier now has the
// guest's rather than the launcher's, so both spellings arrive.
//
// kCFPreferencesAnyApplication is deliberately not the guest's: that is the
// domain the device speaks in -- AppleLanguages and the rest -- and reading it
// from the host is the right answer, not a leak. It is also where
// -objectForKey: goes when the guest's own store has no key, so answering it
// here as the guest's would make that read a loop.
bool ObjCBridge::guestPrefsDomain(void* application_id) {
    if (!Ios32GuestPreferencesAvailable()) return false;
    id name = (id)application_id;
    if (!name) return true;
    if (![name isKindOfClass:NSString.class]) return false;
    if ([name isEqualToString:(NSString*)kCFPreferencesCurrentApplication]) return true;
    return g_guest_prefs_id && [name isEqualToString:g_guest_prefs_id];
}

// The identifier that domain is under, for the one function that has to name
// it rather than be handed it.
void* ObjCBridge::guestPrefsIdentifier() { return (void*)g_guest_prefs_id; }

}  // namespace ios32

// The keychain, kept in the guest's own container instead of nowhere.
//
// What answered _SecItem* before this was an empty store that forgot whatever
// it was given: SecItemAdd said it had worked and kept nothing, and
// SecItemCopyMatching answered errSecItemNotFound for ever. The reasoning was
// that an empty store is a state every keychain wrapper already handles,
// because it is what a first launch sees. That is true, and it is exactly the
// trap: an app that writes a value on its first launch and reads it back on
// its second is told, every single time, that this is still its first.
//
// A guest can lose a save to it, and lose it before the player can see anything
// happen. Where a settings format's version lives in the keychain rather than
// in the defaults, written by the KeychainItemWrapper idiom of its day, and a
// launch that does not find the current version there converts the old layout
// to the new, a read that always fails runs the one-time conversion on every
// launch. The old keys it converts *from* may be long gone from the defaults,
// so every one of them reads as zero -- and those zeros are written over the
// blob that held the real numbers, before the guest draws a frame.
//
// So the store is real, and it is this guest's. Per guest for the reason the
// preferences are per guest: "password" and "token" are what apps of this era
// call things, one key space would let the second app read the first one's
// secret, and a person deleting an app should take its secrets with it -- which
// happens by itself here, because this is inside `data/<id>` and that is the
// first thing removeGuestData takes. In `data/<id>` rather than somewhere only
// this host knows about, for the reason the preference plist is there: a save
// restored by hand is not restored at all if half of it cannot be put back.
//
// Beside the guest's Documents and Library rather than inside its Library,
// because a phone keeps an app's keychain outside the app's container. Inside
// Library the guest could see it, and an app that empties its own Library to
// reset itself would take the keychain with it, which on a phone survives
// that. `data/<id>/Keychain` is not linked into the guest's home at all.
//
// Not the host's own keychain, which was the other half of the old reasoning
// and still stands of the launcher. That one is the launcher's identity: every
// guest's items would be filed under it, one app's secrets would be visible to
// the next, and nothing here would ever take them away again. None of it is so
// of a standalone app, whose process is the guest to the system: it has the
// system's keychain and nothing of what follows. See setGuestKeychain.
//
// In the clear, which the name argues against. There is no secret in here that
// this process is not already holding in plain sight -- the guest's own memory,
// its defaults plist and its documents all sit in the same container and are
// readable by anything that can read this file. Encrypting it under a key kept
// beside it would say otherwise without being true.
static NSString* g_guest_keychain_path = nil;
static NSMutableArray* g_guest_keychain = nil;

// Whether a name in a query is an attribute to match on.
//
// The four prefixes are the whole of the search vocabulary -- r_ is what to
// return, m_ is how to match, u_ is what to use, v_ is the value itself -- so a
// name out of that family this has never heard of is still not mistaken for an
// attribute. They are the constants' own values: a dictionary built out of
// kSecReturnData and kSecMatchLimit really is keyed by @"r_Data" and
// @"m_Limit", which are the keychain's on-disk schema names.
static bool Ios32KeychainIsFilter(id key) {
    if (![key isKindOfClass:NSString.class]) return false;
    NSString* name = key;
    for (NSString* prefix in @[ @"r_", @"m_", @"u_", @"v_" ]) {
        if ([name hasPrefix:prefix]) return false;
    }
    // And three attributes that are not identity: how the item is protected
    // (kSecAttrAccessible), whose access group it is in, and whether it syncs.
    // A wrapper names them on the way in and not on the way out at least as
    // often as the other way round, and an item that cannot be found again is
    // the whole of the failure this exists to stop.
    return !([name isEqualToString:@"pdmn"] || [name isEqualToString:@"agrp"] ||
             [name isEqualToString:@"sync"]);
}

// The value as a store can keep it: everything the guest handed over, copied
// into this side's own memory and checked on the way.
//
// Not a nicety. +[NSData dataWithBytes:length:] can answer with a data whose
// bytes are the guest's own -- see Ios32GuestData -- and a store that kept one
// would be holding a window the next session empties. The walk itself has to be
// the careful one for the reason ios32SanitisedPlist gives: a guest can put
// anything at all in a dictionary, and asking a pointer that was never an
// object what type it is ends the host rather than the call.
static id Ios32KeychainStorable(id value) {
    if (!value) return nil;
    bool dropped = false;
    id safe = ios32SanitisedPlist(value, 0, &dropped);
    if (!safe) return nil;
    CFPropertyListRef copied = CFPropertyListCreateDeepCopy(
        nullptr, (CFPropertyListRef)safe, kCFPropertyListImmutable);
    return copied ? [(id)copied autorelease] : nil;
}

// A query as the system's keychain is to be asked it, or nil for what is no
// query. The call is made with the turn lent, so everything the guest can still
// write to is copied out of its reach first. What is no property list is there
// as it is: a key or a certificate, an access control, a context to
// authenticate in.
static NSDictionary* Ios32KeychainForSystem(id query) {
    if (![query isKindOfClass:[NSDictionary class]]) return nil;
    NSMutableDictionary* asked = [NSMutableDictionary dictionary];
    for (id key in (NSDictionary*)query) {
        id value = ((NSDictionary*)query)[key];
        id name = Ios32KeychainStorable(key);
        id kept = Ios32KeychainStorable(value);
        if (!kept && ios32PlistSafe(value, 0)) kept = value;
        if (name && kept) asked[name] = kept;
    }
    return asked;
}

static void Ios32KeychainFlush(void) {
    if (!g_guest_keychain_path) return;
    NSError* err = nil;
    NSData* data = [NSPropertyListSerialization dataWithPropertyList:g_guest_keychain
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data || ![data writeToFile:g_guest_keychain_path
                            options:NSDataWritingAtomic
                              error:&err]) {
        NSLog(@"ios32: could not write %@ (%@); this guest's keychain is only in "
               "memory",
              g_guest_keychain_path, err.localizedDescription);
    }
}

// An item's number, which is what a persistent reference names it by. The
// store's own: it is in no answer, and no query can ask for it.
static NSString* const kIos32KeychainRow = @"rowid";

static long long Ios32KeychainNextRow(void) {
    long long last = 0;
    for (NSDictionary* item in g_guest_keychain) {
        id row = item[kIos32KeychainRow];
        if ([row isKindOfClass:NSNumber.class]) last = std::max(last, [row longLongValue]);
    }
    return last + 1;
}

// Points the store at this guest's file, in `dir` (data/<id>/Keychain). Called
// from setGuestContainer beside Ios32SetGuestPreferences, which is the one
// place that knows both halves.
static void Ios32SetGuestKeychain(NSString* identifier, NSString* dir) {
    [g_guest_keychain_path release];
    [g_guest_keychain release];
    g_guest_keychain_path = nil;
    g_guest_keychain = nil;
    if (!identifier.length || !dir.length) return;

    NSError* err = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:&err]) {
        NSLog(@"ios32: could not make %@ (%@); the guest's keychain forgets what it "
               "is given, as it always did",
              dir, err.localizedDescription);
        return;
    }
    g_guest_keychain_path =
        [[[dir stringByAppendingPathComponent:identifier]
            stringByAppendingPathExtension:@"plist"] retain];
    g_guest_keychain = [[NSMutableArray alloc] init];
    // Each item mutable, because an update writes into one in place. Anything
    // in the file that is not a dictionary is left out rather than trusted:
    // this file is one a person is invited to bring across by hand.
    for (id item in [NSArray arrayWithContentsOfFile:g_guest_keychain_path]) {
        if ([item isKindOfClass:NSDictionary.class]) {
            [g_guest_keychain addObject:[[item mutableCopy] autorelease]];
        }
    }
    for (NSMutableDictionary* item in g_guest_keychain) {
        if (![item[kIos32KeychainRow] isKindOfClass:NSNumber.class]) {
            item[kIos32KeychainRow] = @(Ios32KeychainNextRow());
        }
    }
    // Said out loud for the reason the preferences line is: this is the answer
    // to "where did my save go", and a person who has to find the file should
    // be able to read the path out of the log rather than work it out.
    NSLog(@"ios32: %@ keeps its keychain in %@ (%lu item%s)", identifier,
          g_guest_keychain_path, (unsigned long)g_guest_keychain.count,
          g_guest_keychain.count == 1 ? "" : "s");
}

// Whether the guest gets one; see the trap, which asks before it answers.
static bool Ios32GuestKeychainAvailable(void) { return g_guest_keychain != nil; }

// What a reference stands for, as the attributes of an item: a key's bytes with
// all it says of itself -- the hash of its public half among it, by which two
// keys under one tag are two items -- and a certificate's with its subject.
// Nil for anything else, an identity included: there is no public way to make
// one of a key and a certificate again.
static NSMutableDictionary* Ios32KeychainOfReference(id ref) {
    if (!ref || !ios32PlistSafe(ref, 0)) return nil;
    NSMutableDictionary* item = [NSMutableDictionary dictionary];
    const CFTypeID type = CFGetTypeID((CFTypeRef)ref);
    if (type == SecKeyGetTypeID()) {
        NSData* bytes = [(id)SecKeyCopyExternalRepresentation((SecKeyRef)ref, nullptr) autorelease];
        if (!bytes) return nil;
        NSDictionary* said = [(id)SecKeyCopyAttributes((SecKeyRef)ref) autorelease];
        for (id key in said) {
            if (Ios32KeychainIsFilter(key)) item[key] = said[key];
        }
        item[@"class"] = @"keys";
        item[@"v_Data"] = bytes;
        return item;
    }
    if (type == SecCertificateGetTypeID()) {
        NSData* bytes = [(id)SecCertificateCopyData((SecCertificateRef)ref) autorelease];
        if (!bytes) return nil;
        NSString* subject = [(id)SecCertificateCopySubjectSummary((SecCertificateRef)ref) autorelease];
        if (subject) item[@"labl"] = subject;
        item[@"class"] = @"cert";
        item[@"v_Data"] = bytes;
        return item;
    }
    return nil;
}

// The other way: the key or the certificate an item holds, or nil where its
// bytes are neither. A key that does not say which half it is is a public one,
// as the keychain's own column has it, and one that names no algorithm is RSA,
// the only one there was.
static id Ios32KeychainReference(NSDictionary* item) {
    NSData* bytes = item[@"v_Data"];
    if (![bytes isKindOfClass:NSData.class]) return nil;
    if ([item[@"class"] isEqual:@"cert"]) {
        return [(id)SecCertificateCreateWithData(nullptr, (CFDataRef)bytes) autorelease];
    }
    if (![item[@"class"] isEqual:@"keys"]) return nil;
    NSDictionary* kind = @{
        (id)kSecAttrKeyType : [item[@"type"] description] ?: (id)kSecAttrKeyTypeRSA,
        (id)kSecAttrKeyClass : [item[@"kcls"] description] ?: (id)kSecAttrKeyClassPublic,
    };
    CFErrorRef why = nullptr;
    SecKeyRef key = SecKeyCreateWithData((CFDataRef)bytes, (CFDictionaryRef)kind, &why);
    if (!key) {
        NSLog(@"ios32: the guest's keychain holds %lu bytes that are no key of type %@, class %@ (%@); its "
               "reference is nil",
              (unsigned long)bytes.length, kind[(id)kSecAttrKeyType], kind[(id)kSecAttrKeyClass],
              [(NSError*)why localizedDescription]);
        if (why) CFRelease(why);
    }
    return [(id)key autorelease];
}

// An item's name for good: its class and its number, the twelve bytes a
// device's persistent reference is.
static NSData* Ios32KeychainPersistentRef(NSDictionary* item) {
    NSMutableData* name = [NSMutableData dataWithLength:12];
    NSData* cls = [[item[@"class"] description] dataUsingEncoding:NSUTF8StringEncoding];
    memcpy(name.mutableBytes, cls.bytes, std::min<size_t>(cls.length, 4));
    const uint64_t row = CFSwapInt64HostToBig((uint64_t)[item[kIos32KeychainRow] longLongValue]);
    memcpy((char*)name.mutableBytes + 4, &row, sizeof row);
    return name;
}

// A key's class and type are numbers the header spells as strings, and a guest
// may write either.
static bool Ios32KeychainSame(id have, id want) {
    if ([have isEqual:want]) return true;
    return [have isKindOfClass:NSNumber.class] != [want isKindOfClass:NSNumber.class] &&
           ([have isKindOfClass:NSString.class] || [want isKindOfClass:NSString.class]) &&
           [[have description] isEqualToString:[want description]];
}

static bool Ios32KeychainMatches(NSDictionary* item, NSDictionary* query) {
    // Named outright, by either kind of reference. A query that is nothing but
    // one asks about that item: read as a query without a condition it was
    // answered with the first item there was, and a deletion by reference
    // emptied the store.
    if (id name = query[@"v_PersistentRef"]) {
        if (![name isEqual:Ios32KeychainPersistentRef(item)]) return false;
    }
    if (id ref = query[@"v_Ref"]) {
        NSDictionary* its = Ios32KeychainOfReference(ref);
        if (!its || ![its[@"class"] isEqual:item[@"class"]] || ![its[@"v_Data"] isEqual:item[@"v_Data"]]) {
            return false;
        }
    }
    for (id key in query) {
        if (!Ios32KeychainIsFilter(key)) continue;
        id have = item[key];
        if (!have || !Ios32KeychainSame(have, query[key])) return false;
    }
    return true;
}

// Whether the query asked for something back under this name. The value is
// kCFBooleanTrue in every wrapper there is, which is an NSNumber here; anything
// else present at all is taken as a yes, because that is what the real one does
// with kSecReturnRef.
static bool Ios32KeychainWants(NSDictionary* query, NSString* key) {
    id value = query[key];
    if (!value) return false;
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : true;
}

// The item as SecItemCopyMatching hands its attributes back: without the class
// it was filed under and without the data itself.
//
// That is what the real one answers, and the difference matters. The
// KeychainItemWrapper idiom takes this dictionary, puts kSecClass back and
// kSecReturnData on top of it, and asks again -- so a dictionary that came
// back carrying the data would be asking to match on the data as well.
static NSDictionary* Ios32KeychainAttributes(NSDictionary* item) {
    NSMutableDictionary* out = [NSMutableDictionary dictionary];
    for (id key in item) {
        if ([key isEqual:@"class"] || [key isEqual:@"v_Data"] || [key isEqual:kIos32KeychainRow]) continue;
        out[key] = item[key];
    }
    return out;
}

static id Ios32KeychainResultFor(NSDictionary* item, NSDictionary* query) {
    const bool data = Ios32KeychainWants(query, @"r_Data");
    const bool name = Ios32KeychainWants(query, @"r_PersistentRef");
    // A key's reference is a SecKeyRef and a certificate's a SecCertificateRef,
    // made of the item's bytes. The usual way to a server's public key is to
    // add its bytes here and ask for the reference, and the guest encrypts with
    // what it is given: the attributes, in a dictionary, were read as a key
    // inside Security. A password has no reference on a phone; a wrapper that
    // asks for one goes on to use it as the query for the next call, which the
    // attributes serve for exactly.
    const bool has_ref = [item[@"class"] isEqual:@"keys"] || [item[@"class"] isEqual:@"cert"];
    const bool ref = has_ref && Ios32KeychainWants(query, @"r_Ref");
    const bool attrs = Ios32KeychainWants(query, @"r_Attributes") ||
                       (!has_ref && Ios32KeychainWants(query, @"r_Ref"));
    // More than one is a dictionary of them, whichever they are.
    if (data + name + ref + attrs > 1) {
        NSMutableDictionary* both = attrs ? [[Ios32KeychainAttributes(item) mutableCopy] autorelease]
                                          : [NSMutableDictionary dictionary];
        if (id payload = data ? item[@"v_Data"] : nil) both[@"v_Data"] = payload;
        if (id object = ref ? Ios32KeychainReference(item) : nil) both[@"v_Ref"] = object;
        if (name) both[@"v_PersistentRef"] = Ios32KeychainPersistentRef(item);
        return both;
    }
    if (data) return item[@"v_Data"] ?: (id)[NSData data];
    if (attrs) return Ios32KeychainAttributes(item);
    if (ref) return Ios32KeychainReference(item);
    if (name) return Ios32KeychainPersistentRef(item);
    // Nothing was asked for, which is a legitimate way to ask "is it there?".
    return nil;
}

// The OSStatus values these four answer with, spelled out because the host
// links no Security of its own to take them from.
static constexpr int32_t kIos32SecSuccess = 0;
static constexpr int32_t kIos32SecParam = -50;
static constexpr int32_t kIos32SecDuplicateItem = -25299;
static constexpr int32_t kIos32SecItemNotFound = -25300;

static int32_t Ios32KeychainCopy(NSDictionary* query, id* out) {
    // kSecMatchLimit is a string in the idiom of these apps and a number in the
    // header; both spellings of "more than one" are taken.
    id limit = query[@"m_Limit"];
    const bool all = [limit isEqual:@"m_LimitAll"] ||
                     ([limit isKindOfClass:NSNumber.class] && [limit integerValue] > 1);
    NSMutableArray* found = [NSMutableArray array];
    for (NSDictionary* item in g_guest_keychain) {
        if (!Ios32KeychainMatches(item, query)) continue;
        [found addObject:item];
        if (!all) break;
    }
    if (!found.count) return kIos32SecItemNotFound;
    if (!out) return kIos32SecSuccess;
    if (!all) {
        *out = Ios32KeychainResultFor(found[0], query);
        return kIos32SecSuccess;
    }
    NSMutableArray* results = [NSMutableArray array];
    for (NSDictionary* item in found) {
        if (id one = Ios32KeychainResultFor(item, query)) [results addObject:one];
    }
    *out = results.count ? results : nil;
    return kIos32SecSuccess;
}

static int32_t Ios32KeychainAdd(NSDictionary* attributes, id* out) {
    // A key or a certificate handed over as itself is its bytes and what it
    // says, under what the guest says of it.
    if (id ref = attributes[@"v_Ref"]) {
        NSMutableDictionary* whole = Ios32KeychainOfReference(ref);
        if (!whole) {
            NSLog(@"ios32: the guest's keychain cannot keep a %s", object_getClassName(ref));
            return kIos32SecParam;
        }
        [whole addEntriesFromDictionary:attributes];
        [whole removeObjectForKey:@"v_Ref"];
        attributes = whole;
    }
    // The keychain's own value for a key that does not say which half it is.
    if ([attributes[@"class"] isEqual:@"keys"] && !attributes[@"kcls"]) {
        NSMutableDictionary* whole = [[attributes mutableCopy] autorelease];
        whole[@"kcls"] = (id)kSecAttrKeyClassPublic;
        attributes = whole;
    }
    for (NSDictionary* item in g_guest_keychain) {
        if (Ios32KeychainMatches(item, attributes)) return kIos32SecDuplicateItem;
    }
    NSMutableDictionary* item = [NSMutableDictionary dictionary];
    for (id key in attributes) {
        if (![key isKindOfClass:NSString.class]) continue;
        NSString* name = key;
        // What to return and how to match are the caller's business for this
        // one call; the value and every attribute are the item's.
        if ([name hasPrefix:@"r_"] || [name hasPrefix:@"m_"] ||
            [name hasPrefix:@"u_"]) {
            continue;
        }
        if (id kept = Ios32KeychainStorable(attributes[key])) item[name] = kept;
    }
    if (!item.count) return kIos32SecParam;
    // The two dates the real one fills in, because a wrapper that asked for the
    // attributes back and used them as its next query would otherwise be
    // querying for something the item has and this store does not.
    if (!item[@"cdat"]) item[@"cdat"] = [NSDate date];
    if (!item[@"mdat"]) item[@"mdat"] = item[@"cdat"];
    item[kIos32KeychainRow] = @(Ios32KeychainNextRow());
    [g_guest_keychain addObject:item];
    Ios32KeychainFlush();
    if (out) *out = Ios32KeychainResultFor(item, attributes);
    return kIos32SecSuccess;
}

static int32_t Ios32KeychainUpdate(NSDictionary* query, NSDictionary* changes) {
    NSUInteger touched = 0;
    for (NSMutableDictionary* item in g_guest_keychain) {
        if (!Ios32KeychainMatches(item, query)) continue;
        for (id key in changes) {
            if (![key isKindOfClass:NSString.class]) continue;
            if (id kept = Ios32KeychainStorable(changes[key])) item[key] = kept;
        }
        ++touched;
    }
    if (!touched) return kIos32SecItemNotFound;
    Ios32KeychainFlush();
    return kIos32SecSuccess;
}

static int32_t Ios32KeychainDelete(NSDictionary* query) {
    NSMutableIndexSet* going = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < g_guest_keychain.count; ++i) {
        if (Ios32KeychainMatches(g_guest_keychain[i], query)) [going addIndex:i];
    }
    if (!going.count) return kIos32SecItemNotFound;
    [g_guest_keychain removeObjectsAtIndexes:going];
    Ios32KeychainFlush();
    return kIos32SecSuccess;
}

// SecKeyGeneratePair, whose halves go into the guest's keychain where it asks
// for them to be permanent. The system is asked for a pair that is not: its
// permanent keys would be in the launcher's own keychain, where the guest's
// next search does not look and where one guest's would be beside another's.
static int32_t Ios32KeychainMakePair(NSDictionary* params, SecKeyRef* made_public, SecKeyRef* made_private) {
    id const permanent = (id)kSecAttrIsPermanent;
    NSMutableDictionary* asked = [[Ios32KeychainForSystem(params) mutableCopy] autorelease];
    if (!asked) return kIos32SecParam;
    // What stands outside the two halves is said of both.
    NSMutableDictionary* both = [[asked mutableCopy] autorelease];
    [both removeObjectsForKeys:@[ (id)kSecPrivateKeyAttrs, (id)kSecPublicKeyAttrs ]];
    NSMutableDictionary* halves[2];
    id const names[2] = {(id)kSecPublicKeyAttrs, (id)kSecPrivateKeyAttrs};
    for (int i = 0; i < 2; ++i) {
        halves[i] = [[both mutableCopy] autorelease];
        if ([asked[names[i]] isKindOfClass:NSDictionary.class]) {
            [halves[i] addEntriesFromDictionary:asked[names[i]]];
        }
        NSMutableDictionary* passing = [[halves[i] mutableCopy] autorelease];
        passing[permanent] = @NO;
        asked[names[i]] = passing;
    }
    asked[permanent] = @NO;
#if !TARGET_OS_IPHONE
    // The Mac's other keychain is the one made as a phone's is, and the one
    // that keeps nothing it was not asked to.
    asked[(id)kSecUseDataProtectionKeychain] = @YES;
#endif
    CFErrorRef why = nullptr;
    SecKeyRef secret = SecKeyCreateRandomKey((CFDictionaryRef)asked, &why);
    SecKeyRef open = secret ? SecKeyCopyPublicKey(secret) : nullptr;
    if (!secret || !open) {
        NSError* error = [(id)why autorelease];
        NSLog(@"ios32: no pair of keys was made (%@)", error.localizedDescription);
        if (secret) CFRelease(secret);
        return [error.domain isEqualToString:NSOSStatusErrorDomain] && error.code ? (int32_t)error.code
                                                                                  : kIos32SecParam;
    }
    int32_t status = kIos32SecSuccess;
    SecKeyRef const keys[2] = {open, secret};
    for (int i = 0; i < 2 && status == kIos32SecSuccess; ++i) {
        if (!Ios32KeychainWants(halves[i], permanent)) continue;
        halves[i][@"v_Ref"] = (id)keys[i];
        status = Ios32KeychainAdd(halves[i], nullptr);
    }
    *made_public = open;
    *made_private = secret;
    return status;
}

// A class the system still has whose archive it no longer reads. (For one it
// no longer has at all, see kEraClasses.)
//
// An NSCalendar archived by iPhone OS 2 is one key, NS.identifier, holding
// "gregorian": the locale, the time zone and the week's rules were the
// current ones and were not written. Today's -[NSCalendar initWithCoder:]
// wants NS.locale beside it and takes the archive without one for damage:
// NSCocoaErrorDomain 4864, "Locale has been corrupted!", under the policy that
// sets an error, and NSInvalidUnarchiveOperationException under the one that
// raises. A date picker in a nib carries its calendar, and UIKit reads a nib
// under the first policy -- where one failed object leaves every later decode
// of that unarchiver nil and nothing is said. The nib came back with no
// top-level object at all, so an app whose main nib has a date picker had no
// delegate and no window and never launched.
//
// A nib's unarchiver is told to make this in NSCalendar's place (see
// swapper_once in bindNativeClasses), and what -initWithCoder: answers is a
// real NSCalendar either way: the framework's own decoding for an archive
// that has a locale, which is any that a system since has written, and
// otherwise the calendar the identifier names, as the old one decoded --
// current locale, and the time zone if one was written.
//
// Not UIKit's, and compiled on the harness too: m32run --archivedcalendar
// decodes both kinds through it.
@interface Ios32ArchivedCalendar : NSObject <NSCoding>
@end

@implementation Ios32ArchivedCalendar
- (id)initWithCoder:(NSCoder*)coder {
    [self release];
    if ([coder containsValueForKey:@"NS.locale"])
        return (id)[[NSCalendar alloc] initWithCoder:coder];
    id identifier = [coder containsValueForKey:@"NS.identifier"]
                        ? [coder decodeObjectForKey:@"NS.identifier"]
                        : nil;
    NSCalendar* made = [identifier isKindOfClass:[NSString class]]
                           ? [[NSCalendar alloc] initWithCalendarIdentifier:identifier]
                           : nil;
    // No identifier, or one this system has no calendar for.
    if (!made) made = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    if ([coder containsValueForKey:@"NS.timezone"]) {
        id zone = [coder decodeObjectForKey:@"NS.timezone"];
        if ([zone isKindOfClass:[NSTimeZone class]]) made.timeZone = zone;
    }
    return (id)made;
}
- (void)encodeWithCoder:(NSCoder*)coder {
}
@end

namespace ios32 {

// What a video data output's delegate is asked. Named once: it is spelt out at
// the interception, at the lookup and at the call.
static const char kCaptureOutputSel[] =
    "captureOutput:didOutputSampleBuffer:fromConnection:";

namespace {

// The bridge is a singleton in practice; the +allocWithZone: override is a
// plain C IMP with no room for context, so it has to find it here. The classes
// it is installed on outlive the bridge that built them, so what it finds has
// to be the bridge that is live now -- which is what the constructor's
// assignment is for.
ObjCBridge* g_bridge = nullptr;

}  // namespace

// See the header. Outside the anonymous block above so that the classes
// defined ahead of it in this file can ask.
ObjCBridge* ObjCBridge::live() { return g_bridge; }

// Defined further down, with the reasons; declared here for
// sendBlocksOutsideTheGuest, which has to ask what a receiver is without
// sending it anything.
static bool classDescendsFrom(const void* cls, Class want);

namespace {


// How far the object heap has been handed out, for the whole process rather
// than for a session.
//
// A session's instances outlive it -- that is the design, and the teardown
// takes pains to leave them alive -- but the guest window they live in is the
// same one every session gets, so a cursor that went back to the start handed
// the next app the very bytes the last app's objects were made of. UIKit keeps
// a weak table of every UIViewController the process has ever made, and the
// next app's first nib-decoded controller reads a class pointer out of one of
// those objects: it found half a bridge handle and went to that class's word
// at 0x20. Never reissuing an address *across* a session is what makes an
// object stay an object; within one, an instance whose dealloc has run is out
// of those tables and its block does come back (see recycleInstance), which is
// the only reason a long afternoon of play does not spend the whole heap.
uint32_t g_heap_next = kGuestHeapBase;
id guestAllocWithZone(id self, SEL, void*);
void guestDealloc(id self, SEL);
void traceRetainsOf(Class cls);
void guestSetUndefinedKey(id self, SEL cmd, id value, NSString* key);
id guestUndefinedKey(id self, SEL cmd, NSString* key);
id guestNibBundle(id self, SEL cmd);
void guestLoadView(id self, SEL cmd);
void guestSetTitle(id self, SEL cmd, id title);
BOOL guestEmptyPointInside(id self, SEL cmd, CGPoint point, id event);
double guestHeaderHeight(id self, SEL cmd, id table, long section);
double guestFooterHeight(id self, SEL cmd, id table, long section);
struct Trampoline;

// The guest's own name for one of its classes, answered by whichever session is
// running.
//
// Two apps in one host are each entitled to call a class EAGLView, and the
// runtime's name table has room for one of them -- so neither is given it.
// Every synthesised class is registered under a name of this bridge's making,
// the guest's name is left unclaimed, and a lookup that would have failed
// arrives here instead. What that buys is the nib: it names the classes it
// decodes, UIKit asks the runtime for each by name, and the app that ran first
// would otherwise answer -- handing the second app a view whose every method
// leads into a session that has ended.
objc_hook_getClass g_next_get_class = nullptr;

// A UIKit class an app of the guest's era archived, which this iOS no longer
// has -- and what it means now.
//
// UIKit keeps its retired nib classes around for a very long time and then
// stops. UIRoundedRectButton is the one that stopped: it is how every button
// in a nib built before iOS 7 is spelled, Apple kept it as a deprecated
// subclass of UIButton through iOS 26, and iOS 27 does not have it at all.
// Fourteen of the bundles here archive it.
//
// What that costs is not one button. A nib is decoded as a whole: UINibDecoder
// reaches a class it cannot resolve, abandons the entire archive, and
// -loadNibNamed: answers nil. Such a nib decodes the guest's own views -- their
// initWithCoder: really run -- and then yields no top-level objects and leaves
// the controller's `view` outlet unconnected, so guestLoadView falls through to
// UIKit's own -loadView, which looks for the same nib in the launcher's bundle,
// misses, and raises NSInternalInconsistencyException from inside UIKit with
// only UIKit's frames above it. Nothing can catch that, and the emulator goes
// down with the app.
//
// Answering with the modern class is faithful rather than approximate for this
// one, and the archive says so: the button carries `UIButtonType = 1`, so the
// type it wants is on the record and the class name adds nothing to it. It has
// been decoding as a plain system button since iOS 7 regardless -- Apple's own
// compatibility subclass added no drawing of its own.
//
// UIPushButton is the older of the two: UIKit's own plain-control button,
// the superclass of the navigation and toolbar buttons until iOS 7, which a
// nib could name directly. A guest's MainWindow.nib can, beside the UIButtons
// it also archives -- and with it gone the whole window fails to decode and the
// app stops before launching. A UIButton is what it would be now; the keys it
// wrote that UIButton does not read are left unread.
//
// Only ever consulted after the runtime has already failed to find the name,
// which is what makes a table like this safe to grow: an entry for a class
// this iOS still has is dead code, not a substitution.
struct EraClass {
    const char* gone;
    const char* now;
};
constexpr EraClass kEraClasses[] = {
    {"UIRoundedRectButton", "UIButton"},
    {"UIPushButton", "UIButton"},
};

// A class the system still has whose archive it no longer reads is another
// matter, and is answered at the decode: see Ios32ArchivedCalendar, above
// this namespace, where an Objective-C class can be declared.

// Set while the bridge asks whether a name is *registered* -- the question
// materialiseClass asks before taking one. The answers below are for a guest
// looking a class up, and they are generous: a registered-looking name is
// tried at every one of its underscores. Asked on registration's behalf they
// were wrong. `ios32_Some_Name_app_Module_StyleSheet` is not registered
// while it is being registered, so the walk went on to `StyleSheet` --
// another class of the same app -- and said the name was taken; so was
// every numbered form, and the class was registered as `swift_s1_0025b774`.
// NSClassFromString(@"Module_StyleSheet") found nothing, the guest's style
// loader built no sheet, and the guest stopped at its first style lookup.
// Forty-odd apps of the corpus had classes named that way, one of them
// forty-eight.
thread_local bool g_registered_only = false;

// The class the runtime has registered under this name -- the hook's generous
// answers left out. See g_registered_only.
Class classRegisteredAs(const char* name) {
    g_registered_only = true;
    Class found = objc_getClass(name);
    g_registered_only = false;
    return found;
}
bool classNameIsRegistered(const char* name) { return classRegisteredAs(name) != nil; }

// objc_allocateClassPair asks the same question inside: it refuses a name the
// runtime's lookup finds, and that lookup reaches the hook too. So a class
// whose registered name ends in another guest class's name was refused even
// once the check above had passed it: "could not register guest class".
// Host memory whose every address has kClassReachBase.. as its low half, for
// the class pairs of a guest that carries a Swift runtime. One region for the
// process, because classes outlive their session; never given back, because
// a class is never disposed of here (see _objc_disposeClassPair).
//
// Why. An in-window instance's first word is the low half of libobjc's
// non-pointer isa -- the class's address with the flag bits or'd in -- and
// libswiftCore reads it as class metadata: WeakReference::unknownAssign
// (swift_unknownWeakAssign) loads the byte sixteen past it and tests bit 0,
// the Swift-class bit of the data word, before it decides between a native
// side table and objc_storeWeak. For a class calloc'd by
// objc_allocateClassPair that address is anywhere in the window: a weak outlet
// faulted in two runs of three, and an objectForKey: in every run.
// Made here, the byte is in kClassReachBase's range, which the guest is given
// as zeros (see bindClasses): an Objective-C class, which is the true answer,
// and libswiftCore goes on to the Objective-C weak functions this bridge
// answers.
static uint8_t* classReachHost() {
    static uint8_t* const region = []() -> uint8_t* {
        for (uint64_t hi = 7; hi < 64; ++hi) {
            void* want = reinterpret_cast<void*>((hi << 32) | kClassReachBase);
            void* got = mmap(want, kClassReachSize, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANON, -1, 0);
            if (got == want) return static_cast<uint8_t*>(got);
            if (got != MAP_FAILED) munmap(got, kClassReachSize);
        }
        NSLog(@"ios32: no host memory with the class reach's low half could be "
              @"had; classes are made where libobjc puts them");
        return nullptr;
    }();
    return region;
}
