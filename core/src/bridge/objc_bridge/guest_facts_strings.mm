// Part of core/src/bridge/objc_bridge.mm: what a guest is: its era, its compiler, its user agent, and its strings, resources and languages.
// Whether the guest was drawn for bars it lays its content out behind.
//
// iOS 7 made every bar translucent and every controller's view full height,
// and UIKit decided which layout an app got by the SDK it was built against --
// so this is that test, made the same way and from the same fact. An app of
// iphoneos7.0 can have a nib that puts its map at y=64, which is the status bar
// and the bar together: the view is full height and the map begins below where the
// chrome ends. An app of iphoneos4.2 or 6.1 was drawn the other way, its view
// starting below an opaque bar, and is left alone.
//
// It matters here because the launcher gives the guest's bars an opaque look --
// this year's glass is not what any of these apps was drawn for -- and has to say
// apart from it whether the page begins behind them. See barIsSeenThrough.
bool ObjCBridge::guestDrawsBehindItsBars() {
    if (behind_bars_asked_) return behind_bars_;
    NSBundle* bundle = (NSBundle*)guestBundle();
    // The answer first and the flag after it, because the launcher asks this
    // on the main thread now as well (see +guestDrawsBehindItsBars) and a
    // guest's worker asking in between would read the flag with no answer.
    behind_bars_ = linkedSdkOf(bundle.infoDictionary) >= 7.0;
    behind_bars_asked_ = true;
    return behind_bars_;
}

// See objc_bridge.h. "iphoneos7.0", "iphoneos3.1.3", "7.0", "4.2 Seed 2" --
// the first run of digits is the major version and the next the minor one in
// every spelling these apps use.
double linkedSdkNamed(const char* sdk_name, const char* platform_version) {
    for (const char* s : {sdk_name, platform_version}) {
        while (s && *s && (*s < '0' || *s > '9')) ++s;
        if (s && *s) return atof(s);
    }
    return 0;
}

double linkedSdkOf(const void* info_plist) {
    NSDictionary* info = (NSDictionary*)info_plist;
    const auto named = [info](NSString* key) -> const char* {
        id value = info[key];
        return [value isKindOfClass:[NSString class]] ? [(NSString*)value UTF8String] : nullptr;
    };
    return linkedSdkNamed(named(@"DTSDKName"), named(@"DTPlatformVersion"));
}

// What a guest built against an SDK before iOS 10 is told its system is: the
// last one with a single-digit major. Code written before there was an iOS 10
// reads the major as the first character -- -substringToIndex:1, or
// -characterAtIndex:0 -- and "27.0" is iOS 2 to it. A guest that tests `> 2`
// that way before it makes its iPod music player makes none, and uses the
// player through a null pointer. Nothing such an app can do depends on a system
// newer than the SDK it was built with, so 9.3.5 takes away no path it could
// have taken, and every "is it at least 4.0 / 7.0" test still passes. Apps
// built against iOS 10 or later knew of two-digit majors and keep the truth; an
// Info.plist that names no SDK at all is older still.
const char* ObjCBridge::eraSystemVersion() {
    if (era_version_asked_) return era_version_.empty() ? nullptr : era_version_.c_str();
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return nullptr;
    era_version_asked_ = true;
    if (linkedSdkOf(bundle.infoDictionary) < 10.0) era_version_ = "9.3.5";
    return era_version_.empty() ? nullptr : era_version_.c_str();
}

// Which compiler built the guest, as far as its Info.plist says: DTCompiler
// names it ("4.2" for gcc, com.apple.compilers.llvmgcc42, ...llvm.clang.1_0),
// and where it is empty the SDK says it -- an app built against the iOS 5 SDK
// or later was clang's unless it said otherwise, and one that names no SDK is
// older than any of clang's. The answer is what lays out a
// libstdc++ file stream; see LibcBridge::fileStreamLayout.
bool ObjCBridge::guestBuiltBeforeClang() {
    if (before_clang_asked_) return before_clang_;
    before_clang_asked_ = true;
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return before_clang_;
    id compiler = [bundle objectForInfoDictionaryKey:@"DTCompiler"];
    if ([compiler isKindOfClass:[NSString class]] && [(NSString*)compiler length]) {
        before_clang_ = [(NSString*)compiler rangeOfString:@"clang"].location == NSNotFound;
        return before_clang_;
    }
    before_clang_ = linkedSdkOf(bundle.infoDictionary) < 5.0;
    return before_clang_;
}

// Whether the guest's clang took NSObject's layout as fixed ABI. Xcode 11's
// does, and for a class whose superclass is NSObject itself it writes the
// ivar offsets into the code as constants -- on 32-bit, from the four-byte
// isa on -- rather than loading the _OBJC_IVAR_$_ globals. Relocating those
// globals moves nothing, and an instance made in place, with the host's
// eight-byte isa at its start, has its first ivar written over that isa's
// high half: a helper that stores its CLLocationManager there reads as guest
// bytes from then on.
//
// Read off the Info.plist, as the compiler questions above are: DTXcode is
// the Xcode that built it ("1150"), and where that is missing the SDK is the
// next best witness, iOS 13 being Xcode 11's.
bool ObjCBridge::guestIvarsAtFixedOffsets() {
    if (fixed_offsets_asked_) return fixed_offsets_;
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return false;
    fixed_offsets_asked_ = true;
    id xcode = [bundle objectForInfoDictionaryKey:@"DTXcode"];
    if ([xcode isKindOfClass:[NSString class]] && [(NSString*)xcode length]) {
        fixed_offsets_ = [(NSString*)xcode intValue] >= 1100;
        return fixed_offsets_;
    }
    fixed_offsets_ = linkedSdkOf(bundle.infoDictionary) >= 13.0;
    return fixed_offsets_;
}

// Not only a direct NSObject subclass. The compiler's test is whether it can
// see the @implementation of every class between this one and NSObject, which
// one file holding a class and its superclass satisfies as well: a class two
// below NSObject then stores its first ivar at +4 as a constant, over the high
// half of the isa, and every send to it after goes to guest bytes. Whether a
// particular file saw them all is not something this side can tell, so every
// class whose chain up to NSObject is the guest's own is laid out the guest's
// way -- and its offset globals keep the guest's values, so the code that does
// load them reads the same block the constants do.
bool ObjCBridge::guestLayoutIsFixed(const void* cls) {
    if (!cls || !guestIvarsAtFixedOffsets()) return false;
    static Class const root = [NSObject class];
    for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {
        if (c == root) return c != (Class)cls;
        auto own = synthesised_guest_.find((const void*)c);
        if (own == synthesised_guest_.end() || !own->second) return false;
    }
    return false;
}

uint32_t ObjCBridge::fixedLayoutGuestClass(const void* cls) {
    if (!guestLayoutIsFixed(cls)) return 0;
    // Only a class with ivars, its own or inherited: one without has nothing
    // to write over the isa, and is made in place exactly as before.
    if (guestDeclaredSize(cls) <= 4) return 0;
    auto own = synthesised_guest_.find(cls);
    return own == synthesised_guest_.end() ? 0 : own->second;
}

void* ObjCBridge::guestUserAgent() {
    if (guest_agent_) return guest_agent_;
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return nullptr;
    NSString* name = [bundle objectForInfoDictionaryKey:@"CFBundleName"];
    if (!name.length) name = [bundle objectForInfoDictionaryKey:@"CFBundleExecutable"];
    if (!name.length) return nullptr;
    NSString* version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (!version.length) version = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    NSString* cf = [[NSBundle bundleWithIdentifier:@"com.apple.CFNetwork"]
        objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    struct utsname machine;
    uname(&machine);
    guest_agent_ = (void*)[[NSString
        stringWithFormat:@"%@/%@ CFNetwork/%@ Darwin/%s", name,
                         version.length ? version : @"1", cf.length ? cf : @"1",
                         machine.release] retain];
    NSLog(@"ios32: net: the guest introduces itself as %@", (NSString*)guest_agent_);
    return guest_agent_;
}

bool ObjCBridge::guestCStringIsWhole(uint32_t addr) const {
    if (!addr) return true;
    const uint32_t end = memory_.regionEnd(addr);
    if (end <= addr) return false;
    return memchr(memory_.host(addr), 0, end - addr) != nullptr;
}

std::string ObjCBridge::guestString(uint32_t addr) const {
    if (!addr) return {};
    // Bounded by the mapped region it starts in. Bridge code runs with the
    // guest fault handler disarmed, so an unmapped page here is fatal rather
    // than recoverable -- the bound has to come first.
    //
    // The region is the bound and the cap only a backstop for the copy, as it
    // is in libc_bridge's gstr: 4096 cut every guest C string at its four
    // thousandth byte, which is a path's length and not a document's.
    uint32_t end = memory_.regionEnd(addr);
    if (end <= addr) return {};
    uint64_t cap = end - addr;
    constexpr uint64_t kGuestStringCap = 16u << 20;
    if (cap > kGuestStringCap) cap = kGuestStringCap;
    const char* p = reinterpret_cast<const char*>(memory_.host(addr));
    return std::string(p, strnlen(p, static_cast<size_t>(cap)));
}

NSString* ObjCBridge::guestLproj() {
    if (guest_lproj_) return (NSString*)guest_lproj_;
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return nil;
    NSArray<NSString*>* have = bundle.localizations;
    // The system's own list rather than +[NSLocale preferredLanguages], which
    // is filtered down to what the running app says it supports. The guest is
    // the app here in every sense that matters to a person reading the screen,
    // and its languages are its own.
    NSArray<NSString*>* want =
        [NSUserDefaults.standardUserDefaults stringArrayForKey:@"AppleLanguages"];
    // The directory as it is actually named on disk, keyed by the code
    // Foundation reduces it to.
    //
    // -localizations answers in canonical codes -- "ja", "en" -- whatever the
    // directories are called, and a bundle of this era calls them
    // `Japanese.lproj` and `English.lproj`. Building the name back out of the
    // code asked for `ja.lproj`, which does not exist, so every lookup fell
    // through to the bundle root and the guest came up in its development
    // language: an app that ships both showed English on a Japanese phone.
    NSMutableDictionary<NSString*, NSString*>* named = [NSMutableDictionary dictionary];
    NSFileManager* fm = NSFileManager.defaultManager;
    for (NSString* entry in [fm contentsOfDirectoryAtPath:bundle.bundlePath error:nil]) {
        if (![entry.pathExtension isEqualToString:@"lproj"]) continue;
        NSString* base = entry.stringByDeletingPathExtension;
        NSString* code = [NSLocale canonicalLanguageIdentifierFromString:base];
        if (code.length && !named[code]) named[code] = entry;
        // And under its own name too, for a directory Foundation does not
        // recognise: matching it exactly is better than not matching it.
        if (!named[base]) named[base] = entry;
    }
    for (NSString* language in want) {
        // "ja-JP" should find a ja.lproj; the region qualifier is modern and
        // the bundles are not.
        for (NSString* code in @[language, [language componentsSeparatedByString:@"-"][0]]) {
            if (!code.length) continue;
            NSString* dir = named[code];
            if (!dir && [have containsObject:code]) {
                dir = [code stringByAppendingPathExtension:@"lproj"];
            }
            if (!dir) continue;
            guest_lproj_ = (void*)[dir retain];
            NSLog(@"ios32: the guest's strings come from %@", dir);
            return (NSString*)guest_lproj_;
        }
    }
    return nil;
}

NSString* ObjCBridge::guestResource(NSString* name, NSString* type) {
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return nil;
    // No name at all. NSBundle and the CFBundle under it do not answer nil
    // for that: with a type, the lookup is "any resource of this type" and
    // the first one found is the answer; with neither, CFBundle's
    // CFBundleCopyResourceURL answers the first resource the bundle has. A
    // guest of 2009 can make its music players with -init, which looks up
    // (nil, nil) and makes a file URL of the answer -- +fileURLWithPath:
    // raised for nil then as it does now, so the answer was a path. Nil was
    // answered here for any nil name, and that raise ended such a guest's
    // audio set-up on every launch.
    //
    // Today's NSBundle answers nil for (nil, nil) where CFBundle still
    // answers, so that one is asked of CFBundle; the localisation is asked
    // first for a type, as for a name.
    if (!name && !type) {
        CFBundleRef cf = CFBundleCreate(nullptr, (CFURLRef)bundle.bundleURL);
        CFURLRef first = cf ? CFBundleCopyResourceURL(cf, nullptr, nullptr, nullptr) : nullptr;
        NSString* path = first ? [[(NSURL*)first path] copy] : nil;
        if (first) CFRelease(first);
        if (cf) CFRelease(cf);
        return guestShortPath([path autorelease]);
    }
    if (NSString* lproj = guestLproj()) {
        NSString* path = [bundle pathForResource:name ofType:type inDirectory:lproj];
        if (path) return guestShortPath(path);
    }
    return guestShortPath([bundle pathForResource:name ofType:type]);
}

// One string out of the guest's own .strings file, in the .lproj guestLproj
// chose.
//
// Cached per table, because a guest asks for its strings one at a time and
// there is no reason to read and parse the file for each. A table that is not
// there caches as an empty dictionary, so a guest with no .strings at all
// costs one failed open and not one per string.
//
// -dictionaryWithContentsOfFile: reads both spellings: the old-style
// "key" = "value"; text and the binary plist an old Xcode compiled it into,
// which is what the bundles of this era actually ship.
// The languages the person wants, in the guest's own vocabulary.
//
// Foundation's own answer is wrong here twice over. It is filtered down to
// what the *running app* declares it supports -- and the running app is this
// launcher, whose ja and en say nothing about what the guest ships. And it
// carries the modern region qualifier: an app of 2011 compares
// preferredLanguages[0] against "ja", and today's Foundation hands it
// "ja-JP", which matches nothing: the app comes up in English on a Japanese
// phone, whether it asks directly or through NSUserDefaults.
//
// So: the system's own order out of AppleLanguages, bare codes first,
// deduplicated -- which is what this era was written against. The same
// reasoning as guestLproj, and for the same reason: the guest is the app in
// every sense that matters to a person reading the screen.
NSArray* ObjCBridge::guestLanguages() {
    NSMutableArray<NSString*>* out = [NSMutableArray array];
    NSArray<NSString*>* want =
        [NSUserDefaults.standardUserDefaults stringArrayForKey:@"AppleLanguages"];
    for (NSString* language in want) {
        // The bare code before the qualified one, because [0] is what the
        // guest reads and the bare form is the one it knows.
        for (NSString* code in @[[language componentsSeparatedByString:@"-"][0],
                                 language]) {
            if (code.length && ![out containsObject:code]) [out addObject:code];
        }
    }
    if (!out.count) [out addObjectsFromArray:NSLocale.preferredLanguages];
    return out;
}

NSString* ObjCBridge::guestLocalizedString(NSString* key, NSString* table) {
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle || !key) return nil;
    NSString* name = table.length ? table : @"Localizable";
    auto* tables = static_cast<NSMutableDictionary*>(guest_strings_);
    if (!tables) {
        tables = [[NSMutableDictionary alloc] init];
        guest_strings_ = (void*)tables;
    }
    NSDictionary* strings = tables[name];
    if (!strings) {
        NSString* path = nil;
        if (NSString* lproj = guestLproj()) {
            path = [bundle pathForResource:name ofType:@"strings" inDirectory:lproj];
        }
        if (!path) path = [bundle pathForResource:name ofType:@"strings"];
        strings = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
        if (!strings) strings = @{};
        tables[name] = strings;
    }
    id value = strings[key];
    return [value isKindOfClass:NSString.class] ? (NSString*)value : nil;
}

NSString* ObjCBridge::guestShortPath(NSString* path) {
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!path || !bundle || guest_bundle_short_.empty()) return path;
    // Against the bundle's own answer rather than against the directory this
    // was given: NSBundle standardises what it was opened with -- /var becomes
    // /private/var on a device -- so the two are not always spelled the same,
    // and the prefix that is certain to match is the one NSBundle just used to
    // build the path.
    //
    // Not every answer is the guest's own bundle's, though: one bundle's
    // -bundlePath begins /private/var and the next one's -resourcePath, or a
    // URL's path, /var. Where they differ both are standardised.
    NSString* root = bundle.resourcePath;
    NSString* said = path;
    if (![said hasPrefix:root]) {
        root = root.stringByStandardizingPath;
        said = said.stringByStandardizingPath;
    }
    if (!root.length || ![said hasPrefix:root] ||
        (said.length > root.length && [said characterAtIndex:root.length] != '/'))
        return path;
    return [@(guest_bundle_short_.c_str())
        stringByAppendingString:[said substringFromIndex:root.length]];
}

// A list of resources, and the directories a bundle keeps beside them, are
// answered as a name and a base -- "a.wav" in the bundle's own URL -- by the
// CFBundle of a phone as by today's, and a guest can keep the unresolved path
// CFURLGetFileSystemRepresentation writes of each as the name it goes by. Said
// as a whole path instead, no sound was found by the name it was asked for
// under. So the base is what is said the short way. The base of a file in a
// directory or a localisation is that directory, which is the same question
// again.
void* ObjCBridge::guestShortURL(void* url_v) {
    NSURL* url = (NSURL*)url_v;
    if (!url.isFileURL || guest_bundle_short_.empty()) return url_v;
    if (NSURL* base = url.baseURL) {
        NSURL* shown = (NSURL*)guestShortURL((void*)base);
        if (shown == base) return url_v;
        return (void*)([NSURL URLWithString:url.relativeString relativeToURL:shown] ?: url);
    }
    NSString* path = url.path;
    NSString* shown = guestShortPath(path);
    if (!shown || shown == path) return url_v;
    return (void*)[NSURL fileURLWithPath:shown isDirectory:url.hasDirectoryPath];
}

namespace {

// Where a bundle is and what it keeps where: answers with no argument, or one
// that names an executable. A bundle inside the guest's own is asked these as
// often as the guest's own is, and NSBundle resolves the link it was opened
// through.
bool answersBundlePlace(const char* selector) {
    static const char* const kPlaces[] = {
        "bundlePath",           "bundleURL",           "resourcePath",
        "resourceURL",          "executablePath",      "executableURL",
        "privateFrameworksPath", "privateFrameworksURL", "sharedFrameworksPath",
        "sharedFrameworksURL",  "sharedSupportPath",   "sharedSupportURL",
        "builtInPlugInsPath",   "builtInPlugInsURL",   "pathForAuxiliaryExecutable:",
        "URLForAuxiliaryExecutable:",
    };
    for (const char* place : kPlaces)
        if (strcmp(selector, place) == 0) return true;
    return false;
}

}  // namespace

// See objc_bridge.h. The first character sorts out every selector that is
// none of these before a name is compared.
bool retellsResult(const char* selector) {
    if (!selector) return false;
    // A formatter's text, a number's in a locale and a geometry value's
    // description, as iOS 9 spelt them; see eraRetoldText.
    if (eraRetellsText(selector)) return true;
    if (tellsOfObjects(selector)) return true;
    if (answersBundlePlace(selector)) return true;
    switch (selector[0]) {
        case 'p':  // pathForResource:..., pathsForResourcesOfType:...
            return strncmp(selector, "pathForResource:", 16) == 0 ||
                   strncmp(selector, "pathsForResourcesOfType:", 24) == 0;
        case 'U':  // URLForResource:..., URLsForResourcesWithExtension:...
            return strncmp(selector, "URLForResource:", 15) == 0 ||
                   strncmp(selector, "URLsForResourcesWithExtension:", 30) == 0;
        case 'a':
            return strcmp(selector, "absoluteString") == 0;
        case 'r':
            return strcmp(selector, "relativeString") == 0;
        case 'c':
        case 'd':
        case 'e':  // enumeratorAtPath:
        case 's':  // subpathsAtPath:, subpathsOfDirectoryAtPath:error:
            return answersDirectoryListing(selector);
        default:
            return false;
    }
}

// See the declaration.
void* ObjCBridge::eraURLString(void* url_v, void* string_v) {
    if (!url_v || !string_v || !fileURLsNameLocalhost()) return string_v;
    NSString* string = (NSString*)string_v;
    // Only the spelling with an empty host. A URL the guest made out of
    // "file://localhost/..." already says it, and a relative one's string
    // has no scheme to follow.
    if (![string isKindOfClass:NSString.class] || ![string hasPrefix:@"file:///"])
        return string_v;
    static const char kKept = 0;
    id url = (id)url_v;
    NSString* kept = objc_getAssociatedObject(url, &kKept);
    NSString* era = [@"file://localhost" stringByAppendingString:[string substringFromIndex:7]];
    if ([kept isEqualToString:era]) return (void*)kept;
    objc_setAssociatedObject(url, &kKept, era, OBJC_ASSOCIATION_RETAIN);
    return (void*)era;
}

// See objc_bridge.h. CoreFoundation compared the end of a file's name with the type and
// asked for no dot in front of it up to iOS 4 (_CFContentsOfDirectory of CF-476 and
// CF-550; CF-635 asks for one).
void* resourcesTheEraFound(void* found_v, void* everything_v, void* type_v) {
    NSArray* const found = (NSArray*)found_v;
    NSString* const type = (NSString*)type_v;
    NSMutableArray* more = nil;
    for (id one in (NSArray*)everything_v) {
        if (![[one lastPathComponent] hasSuffix:type] || [found containsObject:one]) continue;
        if (!more) more = [NSMutableArray arrayWithArray:found];
        [more addObject:one];
    }
    return more ? (void*)more : found_v;
}

void* ObjCBridge::withResourcesTheEraFound(const char* selector, void* receiver, void* result,
                                           CpuState& cpu) {
    if (guestLinkedSdkTold() >= 5.0 || (strncmp(selector, "pathsForResourcesOfType:", 24) != 0 &&
                                        strncmp(selector, "URLsForResourcesWithExtension:", 30) != 0))
        return result;
    NSString* const type = (NSString*)objectFor(cpu.r[2]);
    if (!type.length) return result;
    // The same question without the type. The third argument is a localization or a
    // bundle's URL, in the forms that have one.
    const char* const second = strchr(strchr(selector, ':') + 1, ':');
    id const third = second[1] ? (id)objectFor(memory_.read<uint32_t>(cpu.sp())) : nil;
    id const everything = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
        (id)receiver, sel_registerName(selector), nil, (id)objectFor(cpu.r[3]), third);
    return resourcesTheEraFound(result, (void*)everything, (void*)type);
}

// See the declaration. Every arm answers what it was given unless it has
// something to say, so a selector of the same name on some other class --
// +[NSBundle pathForResource:ofType:inDirectory:] takes a directory, and
// -absoluteString is an NSURL's -- costs a comparison and no more.
void* ObjCBridge::retoldResult(const char* selector, void* receiver, void* result) {
    if (!selector || !result) return result;
    if (tellsOfObjects(selector) && result != receiver) result = textWithGuestNames(result, receiver);
    if (eraRetellsText(selector))
        return (void*)eraRetoldText(selector, (id)receiver, (id)result);
    if (answersDirectoryListing(selector)) result = inVolumeOrder(result);
    id answer = (id)result;
    if (strcmp(selector, "absoluteString") == 0 || strcmp(selector, "relativeString") == 0) {
        if (!fileURLsNameLocalhost()) return result;
        id url = (id)receiver;
        if (!url || object_isClass(url) || ![url isKindOfClass:NSURL.class]) return result;
        return eraURLString(receiver, result);
    }
    // A path or a URL inside the guest's own bundle, said under the short link
    // like every other answer about it. Of the guest's own NSBundle the first
    // questions are answered before the send and never arrive here; the forms
    // with a directory or a localisation in them, the lists, and all that a
    // bundle inside it is asked, are NSBundle's own answers and came back
    // where the bundle really is. A guest can take the length of the
    // bundle path it was told off the front of each of these to make a
    // relative name, and from the long form what was left began in the middle of the
    // container's path.
    if (guest_bundle_short_.empty() || !receiver || !retellsResult(selector)) return result;
    if (receiver != guest_bundle_ &&
        (object_isClass((id)receiver) || ![(id)receiver isKindOfClass:NSBundle.class]))
        return result;
    auto one = [&](id item) -> id {
        if ([item isKindOfClass:NSString.class]) return guestShortPath((NSString*)item);
        if ([item isKindOfClass:NSURL.class]) return (id)guestShortURL((void*)item);
        return item;
    };
    if ([answer isKindOfClass:NSArray.class]) {
        NSMutableArray* told = [NSMutableArray arrayWithCapacity:[(NSArray*)answer count]];
        for (id item in (NSArray*)answer) [told addObject:one(item)];
        return (void*)told;
    }
    return (void*)one(answer);
}

#if TARGET_OS_IPHONE
namespace {

// Everything a guest may append to one of the short links below, per the
// buffer that made them necessary; see setGuestBundlePath.
constexpr size_t kGuestPathBudget = 198;

// The directory the link directory is made in, where a write there is
// allowed; see guestLinkRoot for why it is this one. With the directory's own
// name, `h` and a one-character bundle after it -- /var/tmp/i32-xxxx/h/X.app,
// 25 bytes -- it is held to less than a device's own container path was, 84,
// which every app's buffers were sized against whether or not they knew it:
// the shortest of them seen here is 128 bytes with a file name still to come.
constexpr char kGuestLinkParent[] = "/var/tmp/";
constexpr size_t kGuestLinkedBundle =
    sizeof kGuestLinkParent - 1 + sizeof "i32-xxxx/h/X.app" - 1;
static_assert(kGuestLinkedBundle == 25 && kGuestLinkedBundle < 84 &&
                  kGuestLinkedBundle < kGuestPathBudget,
              "the linked bundle path is shorter than a device's container");
static_assert(__builtin_memcmp(kGuestLinkParent, "/tmp/", 5) != 0,
              "no path the guest is handed starts with /tmp/");

// What came before a bundle's own name in its path on a device of these apps'
// years: "/var/mobile/Applications/", a UUID of 36 and a slash. A bundle
// linked under its own name in a directory no longer than that has a path no
// longer than the one every buffer in the app was tried against, whatever its
// name is. See setGuestBundlePath.
constexpr size_t kEraBundleParent = sizeof "/var/mobile/Applications/" - 1 + 36 + 1;
static_assert(kEraBundleParent == 62, "the era's bundle parent is 62 bytes");

// Where the guest's one-character links go: a directory of this container's own
// under /var/tmp where a write there is allowed, the container's root where
// that is, Library where neither is.
//
// /var/tmp first because the container is the longest part of every path a guest
// is handed, and in the simulator it is most of the budget below. A guest can
// build a filename in a 128-byte buffer on the stack with a stream object
// beside it; from a 170-byte container the path ran on over the object, whose
// pointer then read back four characters of the container's UUID. A device's
// container is 84 bytes; the simulator's cannot be made shorter from inside it,
// and the simulator, which is no sandbox, does not need it to be:
// `/var/tmp/i32-xxxx` is 17. One directory per container rather than /var/tmp
// itself, because that is the Mac's and every simulator on it shares it -- two
// launchers running at once would each rewrite the other's `h` -- and named
// from the container's path so that a relaunch finds the links it left. A
// device refuses the write and goes on to the two below.
//
// /var/tmp and not /tmp, which it was and which is four bytes shorter. No path
// an app was handed on a device began "/tmp/": its home was under
// /var/mobile and its temporary directory inside that. So a port of a Unix
// programme could keep "/tmp/" for itself, as the spelling of "my temporary
// directory", and rewrite any path that starts with it to
// NSTemporaryDirectory() plus the rest. A guest can do that twice over the
// same name: the path it had already been given, under /tmp/i32-xxxx/h/tmp,
// came out with that prefix in it a second time, the open failed, and the
// guest ended itself. Under /var/tmp no path the guest is handed starts that way.
// Not /private/tmp either: stringByStandardizingPath takes /private off a
// path that exists without it, and the guest would be holding /tmp/ again.
// kGuestLinkParent is the one place the choice is written, and it is checked
// where it is made not to start with "/tmp/".
//
// Two homes there because the two platforms genuinely differ, and one scheme
// has to serve both. A device refuses the root outright -- "you don't have permission
// to save the file g in the folder <container>"; an app may write in
// Documents, Library and tmp and nowhere else. Going to Library everywhere
// spends the simulator's whole margin: its container is 170 of the 198 below,
// `/Library` is eight more, and the link leaves 17 -- shorter than many a
// guest's sound file names, none of which then open. The root leaves 25 there, and
// the device, which never gets it, has 111 either way.
//
// Library of the three a device does allow. tmp and Library/Caches are the
// system's to empty, and these two links are the guest's only route to both
// its resources and its saves -- one vanishing is a game that cannot find its
// own files, with nothing left behind to say why. Documents is what the Files
// app shows a person, and this host tells them to keep their .app folders
// there, so two one-letter entries beside `apps` and `data` are clutter that
// buys nothing. Library is written by the app, never emptied under it, shown
// to no one, and two characters shorter than Documents.
NSString* guestLinkRoot() {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* home = NSHomeDirectory();
    // Asked by writing rather than by TARGET_OS_SIMULATOR: the sandbox is what
    // decides this, a write is the only question it answers, and a host that
    // asks gets the shorter path wherever it is running rather than wherever it
    // was compiled. Once, because the answer cannot change under a live
    // process and a refused write is a line in the device's log every time it
    // is asked.
    static NSString* shared = nil;
    static int shared_writable = -1;
    if (shared_writable < 0) {
        uint32_t mixed = 2166136261u;  // FNV-1a, as setGuestBundlePath names its link
        for (const char* c = home.fileSystemRepresentation; *c; ++c)
            mixed = (mixed ^ static_cast<uint8_t>(*c)) * 16777619u;
        char name[] = "/var/tmp/i32-xxxx";
        static_assert(sizeof name == sizeof kGuestLinkParent + sizeof "i32-xxxx" - 1,
                      "the link directory is made in kGuestLinkParent");
        for (size_t i = 0; i < 4; ++i, mixed /= 36)
            name[sizeof name - 2 - i] = "0123456789abcdefghijklmnopqrstuvwxyz"[mixed % 36];
        NSString* dir = @(name);
        // Made for this user only, and one already there is taken only if it is
        // a real directory of this user's: /var/tmp is everybody's.
        struct stat st {};
        shared_writable =
            [fm createDirectoryAtPath:dir
                withIntermediateDirectories:NO
                                 attributes:@{NSFilePosixPermissions : @0700}
                                      error:nil] ||
            (::lstat(name, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == ::getuid());
        if (shared_writable) shared = [dir copy];
    }
    if (shared_writable) return shared;
    static int root_writable = -1;
    if (root_writable < 0) {
        NSString* probe = [home stringByAppendingPathComponent:@".ios32-writable"];
        [fm removeItemAtPath:probe error:nil];
        root_writable = [fm createDirectoryAtPath:probe
                      withIntermediateDirectories:NO
                                       attributes:nil
                                            error:nil];
        if (root_writable) [fm removeItemAtPath:probe error:nil];
    }
    if (root_writable) return home;
    NSString* root = [home stringByAppendingPathComponent:@"Library"];
    // The system makes it, but a link into a directory that is not there is
    // the same silent degradation this whole scheme is about.
    [fm createDirectoryAtPath:root
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    return root;
}

}  // namespace

std::string guestLinkDirectory() {
    return guestLinkRoot().fileSystemRepresentation;
}
#else
std::string guestLinkDirectory() {
    return std::string();
}
#endif

void ObjCBridge::setGuestBundlePath(const std::string& path) {
    guest_bundle_path_ = path;
    guest_bundle_short_.clear();
    // Derived from the path, so they cannot outlive the one they were derived
    // from. The prefix is worked out here, ahead of every early return below,
    // rather than on its first asking: a second launch names no class, and
    // nothing had asked before it was read. See classPrefixFor.
    class_prefix_ = classPrefixFor(path);
    noteClassPrefix(classPrefix());
    guest_protocols_ = -1;

    // A short name for the guest's directory, because these apps put paths in
    // fixed buffers. A guest can append a filename to -[NSBundle resourcePath]
    // and then do getCString:maxLength:199 on the result, so a path over 198
    // bytes does not truncate -- getCString: refuses outright, leaves the
    // buffer as it found it, and FMOD is handed an empty filename and answers
    // FMOD_ERR_FILE_NOTFOUND without ever reaching fopen: the guest is silent.
    // Staged inside the host's bundle the directory is 138 bytes on a device
    // and 212 in the simulator, so the same code is fine on one and cannot open
    // a file on the other -- and the device number is one container path away
    // from failing too.
    //
    // A one-character link -- see guestLinkRoot for where it goes -- with the
    // bundle's own .app after it (see below) is as short as this can be made:
    // 90 bytes on a device, which leaves 107 of the 198 for whatever the guest
    // puts after it. One character because that margin is what is being
    // fought over: the simulator's container was 170 of the 198 before any of
    // this started, which left 25 -- exactly a guest's longest name --
    // until the links moved under /var/tmp, where the link is 25, inside the
    // guest's home.
    //
    // One character each, though, rather than one character rewritten before
    // each guest. Rewriting is enough for the guest, which is gone before the
    // next one starts; it is not enough for the frameworks, which are not.
    // A splash film is the case: launched first in a fresh process the film
    // plays, launched after any other app the item comes back "The file
    // couldn't be opened because you don't have permission to view it" -- a
    // Cocoa 257 on a file this process can read, which is what AVFoundation
    // reports when the helper it decodes in was not granted the path. The
    // extension it grants is issued for the path it was handed and cached under
    // it, and that path named another app's directory a moment earlier. A name
    // per app is one character still, so the budget above is unchanged.
    //
    // Derived from the directory's own name rather than counted up, so an app
    // gets the same character on every launch and the path it was handed last
    // time still means what it meant.
    //
    // Unconditional rather than simulator-only. The path the guest sees goes
    // into fopen, into NSBundle lookups and into anything it saves and reads
    // back, and one path is easier to reason about than two -- and the device
    // is only short by luck.
    // iOS only, because "the container" is only somewhere on iOS: on the
    // macOS harness NSHomeDirectory() is the person's own home directory, and
    // nothing here has any business leaving a link in it.
#if TARGET_OS_IPHONE
    NSString* real = @(path.c_str());
    NSFileManager* fm = NSFileManager.defaultManager;
    // Inside the guest's home -- setGuestContainer's `h`, which it makes if
    // this comes first -- rather than beside it, because that is where a
    // device kept the bundle: /var/mobile/Applications/<UUID>/X.app, beside
    // Documents. An app of this era finds its saves from its bundle as
    // readily as from NSHomeDirectory(): Unity's Application.dataPath is
    // <bundle>/Data, and a guest's preferences code can take two components off
    // it and put /Documents on the end. Beside the home, that was
    // /var/tmp/i32-xxxx/Documents, which is nothing; its first write threw
    // DirectoryNotFoundException and Mono's unhandled exception was exit(1).
    // Two bytes longer than beside it.
    NSString* root = [guestLinkRoot() stringByAppendingPathComponent:@"h"];
    {
        BOOL dir = NO;
        if (![fm fileExistsAtPath:root isDirectory:&dir]) {
            [fm createDirectoryAtPath:root withIntermediateDirectories:NO attributes:nil error:nil];
        }
        if (![fm fileExistsAtPath:root isDirectory:&dir] || !dir) root = guestLinkRoot();
    }
    // 'h' is missing because it was the container's own name when these links
    // went beside it, and an app keeps the character it was given.
    static const char kNames[] = "0123456789abcdefgijklmnopqrstuvwxyz";
    const size_t names = sizeof(kNames) - 1;
    // FNV-1a over the directory's own name, spelled out rather than taken from
    // std::hash, whose value is only promised to be stable within one build.
    uint32_t mixed = 2166136261u;
    for (char c : path.substr(path.find_last_of('/') + 1))
        mixed = (mixed ^ static_cast<uint8_t>(c)) * 16777619u;

    // And the bundle's own extension after it, as a device's bundle directory
    // always had: X.app. An engine of this era names its own directory from
    // the executable's parent with the last four characters taken off -- it
    // knew they were ".app" -- and puts ".app" back to chdir there. With a
    // bare one-character name that wrote a NUL three bytes before its buffer
    // and changed into a directory that did not exist.
    NSString* extension = real.pathExtension;
    NSString* link = nil;

    // The bundle's own name, where that costs the guest nothing: h/Name.app,
    // as a device had it beside Documents. An app can know what its bundle is
    // called. One finds its localisations by cutting its resource path at
    // "/<name>.app/" -- rangeOfString:, then substringFromIndex: of whatever
    // came back -- and under a one-character name that was NSNotFound, a range
    // exception out of its timer, and an exit.
    //
    // Two things decide it, and either sends the bundle back to one character.
    //
    // The length: only where the directory the link is made in is no longer
    // than what came before the name on a device of the era, so that the
    // whole path is no longer than the one the app was written against. That
    // is so under /var/tmp, where the directory is 20 bytes of the 62. It is
    // not so in a device's own container today, where the same directory is
    // some ninety and the one character is still what keeps a fixed buffer
    // from running over.
    //
    // And the string: the reason above for a name per app holds for this name
    // too. What a framework of this process cached under a path stays cached,
    // so a path that named another app's directory earlier in this process is
    // not handed out again -- two copies of one app, kept in two places, have
    // one name between them. The first to run has it and the other keeps its
    // character. Asked of this process and not of the link on disk: a link
    // left by a process that is gone holds nothing in this one, and
    // setGuestContainer takes the last guest's .app links out of the home
    // whatever they are called.
    //
    // IOS32_BUNDLE_NAME=0 gives every bundle its one character again.
    static const bool named_on = [] {
        const char* v = getenv("IOS32_BUNDLE_NAME");
        return !(v && strcmp(v, "0") == 0);
    }();
    NSString* own_name = real.lastPathComponent;
    if (named_on && extension.length && own_name.length &&
        strlen(root.fileSystemRepresentation) + 1 <= kEraBundleParent) {
        static std::mutex named_mutex;
        static std::map<std::string, std::string>* named_for = new std::map<std::string, std::string>;
        NSString* at = [root stringByAppendingPathComponent:own_name];
        const std::string key = at.UTF8String ?: "";
        std::lock_guard<std::mutex> held(named_mutex);
        auto known = named_for->find(key);
        const bool anothers = known != named_for->end() && known->second != path;
        NSDictionary* was = [fm attributesOfItemAtPath:at error:nil];
        // Something there that is no link is somebody's, as below.
        const bool taken = was && ![was.fileType isEqualToString:NSFileTypeSymbolicLink];
        if (!key.empty() && !anothers && !taken) {
            if (was) [fm removeItemAtPath:at error:nil];
            if ([fm createSymbolicLinkAtPath:at withDestinationPath:real error:nil]) {
                (*named_for)[key] = path;
                link = at;
            }
        } else if (anothers) {
            NSLog(@"ios32: %@ named another app's bundle earlier in this process (%s); "
                  @"this one gets a one-character name",
                  at, known->second.c_str());
        }
    }

    for (size_t i = 0; i < names && !link; ++i) {
        NSString* name = [NSString stringWithFormat:@"%c", kNames[(mixed + i) % names]];
        if (extension.length) name = [name stringByAppendingPathExtension:extension];
        NSString* at = [root stringByAppendingPathComponent:name];
        NSDictionary* was = [fm attributesOfItemAtPath:at error:nil];
        // Anything there that is not a link this made before belongs to
        // someone, and taking a directory away from whoever put it there to
        // save a few bytes is not a trade worth making.
        if (was && ![was.fileType isEqualToString:NSFileTypeSymbolicLink]) continue;
        // A name another app is still using is stepped over rather than taken:
        // the whole point of a name per app is that the one an app was given
        // last time goes on meaning what it meant.
        NSString* to = [fm destinationOfSymbolicLinkAtPath:at error:nil];
        if (was && to && ![to isEqualToString:real] && [fm fileExistsAtPath:to]) continue;
        if (was) [fm removeItemAtPath:at error:nil];
        NSError* err = nil;
        if (![fm createSymbolicLinkAtPath:at withDestinationPath:real error:&err]) {
            NSLog(@"ios32: could not link %@ -> %@ (%@); the guest gets the long path",
                  at, real, err.localizedDescription);
            return;
        }
        link = at;
    }
    if (!link) {
        NSLog(@"ios32: no free name under %@; the guest gets the long path", root);
        return;
    }
    guest_bundle_short_ = link.UTF8String;
    // What is left of the budget, said out loud. The number the guest is up
    // against is the one thing that decides whether a resource opens, and it
    // depends on a container path nobody here chose; the previous scheme
    // cleared a guest's longest name by nothing at all and there was no way to
    // see that short of the file failing to open.
    size_t used = guest_bundle_short_.size() + 1;  // the separator is the guest's
    NSLog(@"ios32: guest resources are %@ (%lu bytes, was %lu; %ld left of %lu)", link,
          (unsigned long)guest_bundle_short_.size(), (unsigned long)path.size(),
          (long)(kGuestPathBudget - used), (unsigned long)kGuestPathBudget);
#endif
}
