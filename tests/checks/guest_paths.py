"""Two spellings a guest does arithmetic on: a path in its bundle under the short link, and a file URL's string with localhost in it."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
from pathlib import Path

from tests.checks.objc_classes import _class_image
from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402


def _guestpaths() -> dict[str, str]:
    """What `m32run --guestpaths` said, by label."""
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--guestpaths", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    return dict(re.findall(r'^  (\S.{0,28}?)\s\s+(\d+|".*")$', out, re.M))


@tier("local")
def check_a_lookup_with_no_name_answers_the_first_resource() -> None:
    """-pathForResource:nil ofType: answers as NSBundle and CFBundle do.

    A lookup with no name is not a lookup of nothing. With a type NSBundle
    answers the first resource of that type; with no type either, the CFBundle
    under it answers the first resource the bundle has. A game of 2009 makes
    its music players with a plain -init that looks up (nil, nil) and makes a
    file URL of the answer -- +fileURLWithPath: raises for nil -- on every
    launch, so the answer was a path. This side answered nil for any nil name,
    and the game's audio set-up ended in that raise.

    m32run --guestpaths asks the guest's bundle, which has one mp3: by type,
    by a type nothing has, by nothing at all, and the URL forms.
    """
    print("\na lookup with no name answers the first resource")
    got = _guestpaths()
    for line in ("no name, a type (1)",
                 "...a type nothing has (1)",
                 "no name, no type (1)",
                 "...as a URL, a type (1)",
                 "...as a URL, no type (1)",
                 "a name and a type (1)"):
        check(line, got.get(line), "1")
    src = read_source("core/src/bridge/objc_bridge.mm")
    res = src[src.index("NSString* ObjCBridge::guestResource(NSString* name, NSString* type) {"):]
    res = res[:res.index("\n}\n")]
    check("no name and no type is CFBundle's first resource, under the short link",
          ("if (!name && !type) {" in res,
           "CFBundleCopyResourceURL(cf, nullptr, nullptr, nullptr)" in res,
           "if (!bundle || !name) return nil;" in res),
          (True, True, False))
    check("...and only a nil the guest sent is asked that way",
          "handleFor(name || !cpu.r[2] ? guestResource(name, type)" in src, True)


@tier("local")
def check_every_bundle_lookup_answers_under_the_short_link() -> None:
    """NSBundle's lookups with a directory or a localisation are short too.

    A guest is told its bundle is at a short link, and -bundlePath,
    -resourcePath and -pathForResource:ofType: all began with it. The forms
    that name a directory or a localisation were left to NSBundle, which
    answers where the bundle really is. A game takes the length of the bundle
    path it was told off the front of -pathForResource:ofType:inDirectory:
    forLocalization:'s answer to make a relative name; from the long path what
    was left began in the middle of the container's, the file it then asked
    for did not exist and its screen stayed black.

    NSBundle keeps what it says of itself, so the answers are one object each
    for as long as the session is.
    """
    print("\nevery lookup in the guest's bundle answers under its short link")
    got = _guestpaths()
    for line in ("in a directory: short (1)",
                 "...and it opens (1)",
                 "for a localization: short (1)",
                 "a missing one: nil (1)",
                 "less the bundle path (1)",
                 "a turn later: bundlePath (1)",
                 "a turn later: bundleURL (1)",
                 "a list: short, in order (1)",
                 "a URL: short (1)",
                 "a bundle inside: short (1)",
                 "...what is in it (1)",
                 "another bundle: as it was (1)"):
        check(line, got.get(line), "1")
    src = read_source("core/src/bridge/objc_bridge.mm")
    told = src[src.index("void* ObjCBridge::retoldResult(const char* selector, void* receiver, void* result) {"):]
    told = told[:told.index("\n}\n")]
    asks = src[src.index("bool retellsResult(const char* selector) {"):]
    asks = asks[:asks.index("\n}\n")]
    check("the answer is shortened on its way back, for a bundle alone",
          ("![(id)receiver isKindOfClass:NSBundle.class]))" in told,
           "return guestShortPath((NSString*)item);" in told,
           'strncmp(selector, "pathForResource:", 16) == 0' in asks,
           'strncmp(selector, "pathsForResourcesOfType:", 24) == 0' in asks,
           'strncmp(selector, "URLForResource:", 15) == 0' in asks),
          (True, True, True, True, True))
    # Both ways a send's object comes back: the libffi path, which reads the
    # question off the selector's cached flags, and the NSInvocation one.
    check("...on both paths a send returns by",
          ("if (retellsResult(c.name)) c.flags |= CachedSel::kRetoldResult;" in src,
           "if ((cs.flags & CachedSel::kRetoldResult) && ret_storage)" in src,
           "obj = retoldResult(sel_getName(sel), (void*)receiver, obj);" in src),
          (True, True, True))
    # The link itself is made only on iOS; the harness names one of its own.
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("...and the harness can name a link where the bridge makes none",
          "void showGuestBundleAt(const std::string& link) { guest_bundle_short_ = link; }" in hdr,
          True)


# The files of a type in a bundle, the first letters of their names in the order they are answered: 1 for "a",
# 2 for "b", 9 for the capital; of a list of URLs, which keeps no order, a bit for each.
_FILES_OF_A_TYPE = """
typedef unsigned short unichar;
typedef const struct __CFArray *CFArrayRef;
@interface NSObject { Class isa; } @end
@interface NSString : NSObject
+ (NSString *)stringWithUTF8String:(const char *)text;
- (NSString *)lastPathComponent;
- (unichar)characterAtIndex:(unsigned)at;
@end
@interface NSURL : NSObject
- (NSString *)lastPathComponent;
@end
@interface NSArray : NSObject
- (unsigned)count;
- (id)objectAtIndex:(unsigned)at;
@end
@interface NSBundle : NSObject
+ (NSBundle *)bundleWithPath:(NSString *)path;
+ (NSArray *)pathsForResourcesOfType:(NSString *)type inDirectory:(NSString *)dir;
- (NSArray *)pathsForResourcesOfType:(NSString *)type inDirectory:(NSString *)dir;
- (NSArray *)pathsForResourcesOfType:(NSString *)type inDirectory:(NSString *)dir forLocalization:(NSString *)name;
- (NSArray *)URLsForResourcesWithExtension:(NSString *)type subdirectory:(NSString *)dir;
@end
extern const void *CFURLCreateWithFileSystemPath(const void *, const void *, long, unsigned char);
extern const void *CFBundleCreate(const void *, const void *);
extern CFArrayRef CFBundleCopyResourceURLsOfType(const void *, const void *, const void *);
extern CFArrayRef CFBundleCopyResourceURLsOfTypeForLocalization(const void *, const void *, const void *, const void *);
extern CFArrayRef CFBundleCopyResourceURLsOfTypeInDirectory(const void *, const void *, const void *);

#define S(text) [NSString stringWithUTF8String:text]
static int first(NSArray *list, unsigned at) {
    int c = [[[list objectAtIndex:at] lastPathComponent] characterAtIndex:0];
    return c == 'X' ? 9 : c - 'a' + 1;
}
static int said(NSArray *list) {
    int all = 0;
    for (unsigned i = 0; i < [list count]; i++) all = all * 10 + first(list, i);
    return all;
}
static int bits(NSArray *list) {
    int all = 0;
    for (unsigned i = 0; i < [list count]; i++) all |= 1 << first(list, i);
    return all;
}
static NSBundle *bundle(void) { return [NSBundle bundleWithPath:S(WHERE)]; }
static NSBundle *french(void) { return [NSBundle bundleWithPath:S(FRENCH)]; }
int ofTheClass(void) { return said([NSBundle pathsForResourcesOfType:S("X.def") inDirectory:S(WHERE)]); }
int ofABundle(void) { return said([bundle() pathsForResourcesOfType:S("X.def") inDirectory:0]); }
int inADirectory(void) { return said([bundle() pathsForResourcesOfType:S("X.def") inDirectory:S("sub")]); }
int inALanguage(void) { return said([french() pathsForResourcesOfType:S("X.def") inDirectory:0 forLocalization:S("fr")]); }
int asURLs(void) { return bits([bundle() URLsForResourcesWithExtension:S("X.def") subdirectory:0]); }
int withItsDot(void) { return said([bundle() pathsForResourcesOfType:S(".X.def") inDirectory:0]); }
int ofNoType(void) { return said([bundle() pathsForResourcesOfType:S("none") inDirectory:0]); }
static const void *place(NSString *at) { return CFURLCreateWithFileSystemPath(0, at, 0, 1); }
static const void *cf(NSString *at) { return CFBundleCreate(0, place(at)); }
int byCFBundle(void) { return bits((NSArray *)CFBundleCopyResourceURLsOfType(cf(S(WHERE)), S("X.def"), 0)); }
int byCFAtAPlace(void) {
    return bits((NSArray *)CFBundleCopyResourceURLsOfTypeInDirectory(place(S(WHERE)), S("X.def"), 0));
}
int byCFInALanguage(void) {
    return bits((NSArray *)CFBundleCopyResourceURLsOfTypeForLocalization(cf(S(FRENCH)), S("X.def"), 0, S("fr")));
}
"""

_FILES_OF_A_TYPE_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/System/Library/Frameworks/Foundation.framework/Foundation'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ __objc_empty_cache, __objc_empty_vtable, dyld_stub_binder, _objc_msgSend,
                   _CFURLCreateWithFileSystemPath, _CFBundleCreate, _CFBundleCopyResourceURLsOfType,
                   _CFBundleCopyResourceURLsOfTypeInDirectory, _CFBundleCopyResourceURLsOfTypeForLocalization ]
    objc-classes: [ NSObject, NSString, NSURL, NSArray, NSBundle ]
...
"""


@tier("mac")
def check_a_type_was_the_end_of_a_name() -> None:
    """The files of a type are, for an app linked before iOS 5, those whose name ends in it.

    CoreFoundation compared the end of the name and asked for no dot before the type up to iOS 4 (CF-550), and
    asks for one since (CF-635). A game of iPhone OS 3 reads every file of the type "Image.def", and one of its 36
    is named with an underscore where the others have the dot: with today's 35 a page of its help had no picture,
    and an assertion of the game's ended the step that made it."""
    print("\nthe files of a type, with and without the dot before it")
    entries = {"ofTheClass": 9123, "ofABundle": 9123, "inADirectory": 12, "inALanguage": 12, "asURLs": 1 << 9 | 0b1110,
               "withItsDot": 1, "ofNoType": 0, "byCFBundle": 1 << 9 | 0b1110, "byCFAtAPlace": 1 << 9 | 0b1110,
               "byCFInALanguage": 0b110}
    since = {**dict.fromkeys(entries, 1), "ofNoType": 0,
             **dict.fromkeys(("asURLs", "byCFBundle", "byCFAtAPlace", "byCFInALanguage"), 0b10)}
    with tempfile.TemporaryDirectory() as tmp:
        where = Path(tmp).resolve()
        for name in ("t.bundle/a.X.def", "t.bundle/b_X.def", "t.bundle/cX.def", "t.bundle/X.def", "t.bundle/d.def",
                     "t.bundle/e.x.def", "t.bundle/sub/a.X.def", "t.bundle/sub/b_X.def",
                     "f.bundle/fr.lproj/a.X.def", "f.bundle/fr.lproj/b_X.def"):
            (where / name).parent.mkdir(parents=True, exist_ok=True)
            (where / name).touch()
        places = f'#define WHERE "{where}/t.bundle"\n#define FRENCH "{where}/f.bundle"\n'
        image = _class_image(Path(tmp), places + _FILES_OF_A_TYPE, _FILES_OF_A_TYPE_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        for sdk, want in (("3.0", entries), ("4.3", entries), ("5.0", since)):
            args = [w for name in want for w in ("--guestcall", hex(at[name] | 1))]
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", sdk, *args],
                               capture_output=True, text=True, timeout=120)
            said = re.findall(r"^  call 0x\w+  returned (?:.*0x([0-9a-f]+)|zero)$", r.stdout, re.M)
            got = [int(v or "0", 16) for v in said]
            check(f"linked against {sdk}", dict(zip(want, got)), want)


@tier("local")
def check_a_bundles_url_keeps_its_base() -> None:
    """A URL that is a name and a base is one still under the short link.

    A list of resources is answered as each file's name in the bundle's URL,
    by the CFBundle of a phone as by today's, and so are the directories a
    bundle keeps beside them. Said under the short link they had become whole
    paths. A game listed its sounds with CFBundleCopyResourceURLsOfType, kept
    the unresolved path CFURLGetFileSystemRepresentation writes of each as the
    sound's name, found none under the name it asked for and played the null
    it got. Measured on an iPhone 5 (Devprobe's fw_bundle_urls).

    A bundle inside the guest's own is asked the same questions, and NSBundle
    resolves the link it was opened through.
    """
    print("\na URL into the bundle keeps the base it is relative to")
    got = _guestpaths()
    for line in ("a list of URLs: a base (1)",
                 "...in a directory (1)",
                 "CFBundle's list: a base (1)",
                 "...for a localization (1)",
                 "CFBundle's one: whole (1)",
                 "the directories: CFBundle (1)",
                 "...NSBundle (1)",
                 "...as paths: short (1)",
                 "the support files: short (1)",
                 "an executable by name (1)"):
        check(line, got.get(line), "1")


@tier("anywhere")
def check_the_bundle_keeps_its_name_where_the_path_allows() -> None:
    """The guest's bundle path ends in the bundle's own name where that is free.

    The bundle the guest is handed is a link, and the link was one character
    and the extension -- h/d.app -- because the path before it could be most of
    a 198-byte buffer. An app can know its own bundle's name: one cuts its
    resource path at "/<name>.app/" to find its localisations, got NSNotFound
    for the range, raised out of substringFromIndex: in its timer and exited.

    So the link is the bundle's own name when two things hold. The directory
    it is made in is no longer than what came before the name on a device of
    the era -- /var/mobile/Applications/<UUID>/, 62 bytes -- so the path is no
    longer than the one the app was written against; under /var/tmp it is 20.
    And no other bundle was handed that string in this process, because what a
    framework cached under a path stays cached: a film opened under a path
    that named another app's directory a moment earlier comes back a Cocoa
    257. Otherwise the bundle has its one character, as before.

    The code is the launcher's alone -- the harness has no home of links -- so
    this reads it.
    """
    print("\nthe bundle keeps its name where the path allows")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::setGuestBundlePath(const std::string& path) {"):]
    fn = fn[:fn.index("\n}\n")]
    named = fn[fn.index("NSString* own_name = real.lastPathComponent;"):]
    named = named[:named.index("for (size_t i = 0; i < names && !link; ++i) {")]
    check("the era's bundle parent is /var/mobile/Applications/, a UUID and a slash",
          'constexpr size_t kEraBundleParent = sizeof "/var/mobile/Applications/" - 1 + 36 + 1;'
          in src and "static_assert(kEraBundleParent == 62," in src, True)
    check("the name is tried before any one-character name",
          0 <= fn.find("NSString* own_name = real.lastPathComponent;")
          < fn.find("for (size_t i = 0; i < names && !link; ++i) {"), True)
    check("...only in a directory no longer than the era's",
          "strlen(root.fileSystemRepresentation) + 1 <= kEraBundleParent" in named, True)
    # The directory the launcher makes its links in, measured: the link
    # parent, the directory's own name and the home.
    parent = re.search(r'constexpr char kGuestLinkParent\[\] = "([^"]*)";', src)
    made = len((parent.group(1) if parent else "") + "i32-xxxx/h") + 1
    check("...which the launcher's own link directory is, with room to spare",
          (made, made <= 62), (20, True))
    check("...and only for a string no other bundle had in this process",
          ("static std::map<std::string, std::string>* named_for" in named,
           "const bool anothers = known != named_for->end() && known->second != path;" in named,
           "if (!key.empty() && !anothers && !taken) {" in named,
           "(*named_for)[key] = path;" in named),
          (True, True, True, True))
    check("...nor over anything there that is not a link",
          "const bool taken = was && ![was.fileType isEqualToString:NSFileTypeSymbolicLink];"
          in named, True)
    check("a bundle that does not get its name gets its one character, as before",
          ("link = at;" in named,
           'NSString* name = [NSString stringWithFormat:@"%c", kNames[(mixed + i) % names]];'
           in fn[fn.index("for (size_t i = 0; i < names && !link; ++i) {"):]),
          (True, True))
    check("...and IOS32_BUNDLE_NAME=0 gives every bundle one",
          ('getenv("IOS32_BUNDLE_NAME")' in fn, "if (named_on && " in named,
           "IOS32_BUNDLE_NAME=0" in (ROOT / "docs/debugging.md").read_text()),
          (True, True, True))
    # The home's own link of that name is made after this one and steps over
    # it, and the sweep of the last guest's .app links keeps one that leads to
    # this guest's bundle.
    home = src[src.index("std::string ObjCBridge::setGuestContainer("):]
    check("the home's sweep of .app links keeps the one that leads to this bundle",
          ("if (own && [to isEqualToString:own]) continue;" in home,
           "![fm fileExistsAtPath:link] &&" in home), (True, True))


@tier("local")
def check_the_executable_is_under_the_short_link() -> None:
    """-executablePath, its URL and _NSGetExecutablePath are under the short link.

    A game saves to its executable's parent's parent plus Documents -- the
    app's own Documents on a phone. The long answer's parent's parent was the
    directory every guest bundle lives in, so its Documents was shared: one
    game read another's save file of the same name as its own and allocated
    profiles until the heap ran out.
    """
    print("\nthe executable is under the short link")
    got = _guestpaths()
    for line in ("executablePath: short (1)",
                 "...two up is its home (1)",
                 "executableURL: short (1)",
                 "...argv agrees (1)"):
        check(line, got.get(line), "1")


@tier("local")
def check_a_bundles_dictionary_says_where_its_info_plist_is() -> None:
    """The guest bundle's infoDictionary carries CFBundleInfoPlistURL.

    The CFBundle of the systems these guests ran on put the place of the
    Info.plist into every bundle's dictionary under CFBundleInfoPlistURL: a
    URL, "Info.plist" relative to the bundle's. Today's leaves it out. A
    device fingerprint takes that URL's path apart at each '/' to find the
    directory two above the file; with no key it split nil, counted nothing,
    took two from the count unsigned and appended the nil it then indexed to
    a string, which raised in the first class the app initialised.

    The key is in the dictionary the guest's bundle is answered with, by
    -infoDictionary, -objectForInfoDictionaryKey: and the CFBundle calls
    alike, under the short link the guest is told its bundle is at.
    """
    print("\nthe guest bundle's dictionary says where its Info.plist is")
    got = _guestpaths()
    for line in ("Info.plist URL: a URL (1)",
                 "...its path: short (1)",
                 "...by its key: the same (1)",
                 "...the file's keys too (1)"):
        check(line, got.get(line), "1")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::guestInfoDictionary() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the URL is Info.plist relative to the bundle's short URL, whatever the host's says",
          ('with_url[@"CFBundleInfoPlistURL"] =\n'
           '            [NSURL URLWithString:@"Info.plist"\n'
           "                   relativeToURL:[NSURL fileURLWithPath:guestShortPath(bundle.bundlePath)\n"
           "                                            isDirectory:YES]];" in fn,
           fn.index("made = folded;") < fn.index('with_url[@"CFBundleInfoPlistURL"]')
           < fn.index("guest_info_ = (void*)[made mutableCopy];")),
          (True, True))
    check("...and the dictionary is made again if the link changes",
          '(pad ? "~ipad" : "~iphone") + "@" + guest_bundle_short_;' in fn, True)


@tier("local")
def check_a_file_url_reads_with_localhost_before_ios_7() -> None:
    """A file URL's string is "file://localhost/..." to a guest of its era.

    The systems before iOS 7 wrote a file URL's string with the host in it. A
    game of 2008 asks CF for a resource's URL, takes CFURLGetString of it and
    skips strlen("file://localhost") characters to reach the path. Today's
    string is "file:///...", so the path lost its first two characters,
    nothing opened, and a length of -1 went to memset in its first layout.

    Only the strings a guest reads are respelled, and only for a guest the
    launcher says was linked before iOS 7: the URL objects, which are what
    UIKit and the rest are handed, are today's.
    """
    print("\na file URL's string has localhost in it for a guest linked before iOS 7")
    got = _guestpaths()
    for line in ("today's is file:/// (1)",
                 "CFURLGetString: localhost (1)",
                 "...the same one twice (1)",
                 "...and 16 in is the path (1)",
                 "absoluteString: localhost (1)",
                 "relativeString: localhost (1)",
                 "an absolute copy: same (1)",
                 "back via CF: the path (1)",
                 "back via NSURL: the path (1)",
                 "...its string unchanged (1)",
                 "...a file URL still (1)",
                 "...and the file is read (1)",
                 "...and its path makes one (1)",
                 "an http URL: as it was (1)",
                 "linked later: file:/// (1)"):
        check(line, got.get(line), "1")
    check("a name is escaped as it was", got.get("a space in the name"),
          '"file://localhost/tmp/a%20b.png"')
    src = read_source("core/src/bridge/objc_bridge.mm")
    era = src[src.index("void* ObjCBridge::eraURLString(void* url_v, void* string_v) {"):]
    era = era[:era.index("\n}\n")]
    check("the string is kept with its URL, which a Get's caller relies on",
          ("if (!url_v || !string_v || !fileURLsNameLocalhost()) return string_v;" in era,
           '![string hasPrefix:@"file:///"]' in era,
           "objc_setAssociatedObject(url, &kKept, era, OBJC_ASSOCIATION_RETAIN);" in era),
          (True, True, True))
    cg = read_source("core/src/bridge/cg_bridge.mm")
    arm = cg[cg.index('if (sym == "_CFURLGetString") {'):]
    arm = arm[:arm.index("\n    }\n")]
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("CFURLGetString is answered by hand through it, and not generated",
          ("objc.eraURLString(url, (void*)CFURLGetString((CFURLRef)url))" in arm,
           "IOS32_GEN(CFURLGetString," in gen),
          (True, False))
    # Which guests: the launcher's, from the same link date that decides what
    # -[UIScreen bounds] answers, and said on every launch so that one app's
    # answer is not the next one's.
    rt = read_source("core/host/guest_runtime.mm")
    check("the launcher says so from the guest's link date, before iOS 7",
          ("setFileURLsNameLocalhost(guestLinkedBefore(app.directory, 7.0));" in rt,
           "static bool guestLinkedBefore(NSString* directory, double version) {" in rt),
          (True, True))


@tier("local")
def check_the_guests_bundle_is_loaded() -> None:
    """The app's own bundle answers that its code is loaded, and that it can be.

    An iPhone 5 answers YES to -load, -isLoaded, -loadAndReturnError: and
    -preflightAndReturnError: of the main bundle. The host's NSBundle finds an
    armv7 executable there and answered NO with NSCocoaErrorDomain 3584.
    """
    print("\nthe guest's bundle is loaded")
    got = _guestpaths()
    check("by all four, with the error left as it was", got.get("the bundle is loaded (1)"), "1")
    check("...and not a bundle whose code nothing has loaded", got.get("...one beside it is not (0)"), "0")


def _homelinks(**env: str) -> dict[str, list[str]]:
    """What `m32run --homelinks` said, by label; a label said twice has both."""
    import os
    base = {k: v for k, v in os.environ.items()
            if k not in ("IOS32_HOME_GUARD", "IOS32_HOME_RELINK", "IOS32_DEVICE_MEDIA")}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--homelinks", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0", **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --homelinks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("the links a guest's home is made of"):]
    got: dict[str, list[str]] = {}
    for label, value in re.findall(r'^  (\S.{0,38}?)\s\s+(\d+|".*")$', out, re.M):
        got.setdefault(label, []).append(value)
    return got


_HOME_REFUSALS = ("Documents moved: refused (1)",
                  "Documents removed: refused (1)",
                  "Library removed by URL: refused (1)",
                  "rename of Library: EPERM (1)",
                  "rename onto Documents: EPERM (1)",
                  "unlink of tmp: EPERM (1)",
                  "remove of Documents/: EPERM (1)",
                  "unlink of the bundle: EPERM (1)",
                  "rmdir of the real tmp: EPERM (1)",
                  "rename of the home: EPERM (1)")

_HOME_INSIDE = ("a file in Documents moves (1)",
                "a file in Documents is removed (1)",
                "rename inside Documents (1)",
                "unlink inside Documents (1)")


@tier("local")
def check_a_guest_cannot_move_what_its_home_is_made_of() -> None:
    """A move, rename or removal of the home's own directories is refused.

    A guest's home is a directory of links this side makes: Documents, Library
    and tmp, and the bundle beside them. On a device those were the
    container's own directories and the sandbox refused to move, rename or
    remove them; here the file manager moved the link like anything else. A
    store library moves "<Documents>/" into Library on a first run: the link
    went, the guest had no Documents, and the directory made in its place
    stood in the shared home for every guest after it.

    m32run --homelinks asks as a guest does, through NSFileManager and through
    rename, unlink, rmdir and remove, by the link and by the directory it
    leads to. Each is answered NO or -1 with EPERM and the link is still
    there; what is inside Documents moves and goes as before.
    IOS32_HOME_GUARD=0 lets all of them through.
    """
    print("\na guest cannot move what its home is made of")
    got = _homelinks()
    check("the harness is given a home of links",
          (got.get("a home is made (1)"), got.get("...of links (1)")), (["1"], ["1"]))
    for line in _HOME_REFUSALS:
        check(line, got.get(line), ["1"])
    check("the file manager's refusal is no permission, over EPERM",
          got.get("...with"), ['"NSCocoaErrorDomain 513 over 1"'] * 2)
    check("...and each time the link is there afterwards",
          got.get("...and the link is there (1)"), ["1", "1"])
    for line in _HOME_INSIDE:
        check(line, got.get(line), ["1"])
    off = _homelinks(IOS32_HOME_GUARD="0")
    check("IOS32_HOME_GUARD=0: every one of them goes through",
          [off.get(line) for line in _HOME_REFUSALS], [["0"]] * len(_HOME_REFUSALS))
    check("...and the links go with them",
          off.get("...and the link is there (1)"), ["0", "0"])
    check("...while what is inside moves either way",
          [off.get(line) for line in _HOME_INSIDE], [["1"]] * len(_HOME_INSIDE))
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('(strcmp(sel_name, "moveItemAtPath:toPath:error:") == 0 ||'):]
    arm = arm[:arm.index("result.handled = true;")]
    check("the file manager asks before it moves or removes, by path and by URL",
          ('strcmp(sel_name, "moveItemAtURL:toURL:error:") == 0' in arm,
           'strcmp(sel_name, "removeItemAtPath:error:") == 0' in arm,
           'strcmp(sel_name, "removeItemAtURL:error:") == 0' in arm,
           "guestHomeEntry(path.stringByExpandingTildeInPath.fileSystemRepresentation)" in arm,
           "code:NSFileWriteNoPermissionError" in arm),
          (True, True, True, True, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("...and so do the C calls, both ends of a rename",
          ('if (!(sym == "_chdir") && objc.guestHomeEntry(path)) {' in libc,
           "for (const std::string* end : {&from, &to}) {" in libc,
           'objc.saidHomeEntryRefused("removefile", path);' in libc),
          (True, True, True))
    entry = src[src.index("bool ObjCBridge::guestHomeEntry(const std::string& asked) {"):]
    entry = entry[:entry.index("\n}\n")]
    check("an entry is known by what the file system says it is, not by its spelling",
          ("if (::lstat(path.c_str(), &st) != 0) return false;" in entry,
           'getenv("IOS32_HOME_GUARD")' in entry),
          (True, True))


_OUT_OF_THE_BUNDLE = ("chdir to the bundle (1)",
                      "fopen of ../Documents/x (1)",
                      "...and stat finds it there (1)",
                      "freopen and copyfile of one (1)",
                      "statvfs and chown of one (1)",
                      "mkdir of ../Documents/x (1)",
                      "...by the bundle's real path (1)",
                      "a climb inside is the kernel's (1)",
                      "writeToFile: of ../Documents/x (1)",
                      "...and it exists there (1)",
                      "copyItemAtPath:toPath: to one (1)",
                      "writeToURL: of one (1)",
                      "standardised, it is Documents (1)",
                      "chdir to .. is the home (1)",
                      "nothing was made beside the bundle (1)")


@tier("local")
def check_a_path_out_of_the_bundle_is_in_the_guests_home() -> None:
    """`../Documents/x` from the bundle is the guest's own Documents.

    A device kept an app's bundle beside its Documents, so an app changed to
    its bundle once and opened "../Documents/settings.dat" from then on, or put
    "/../Documents/save.plist" after -bundlePath and handed it to Foundation.
    The bundle here is a link in the guest's home, and the kernel takes `..`
    from where the link leads: the directory every app's bundle is in. Two
    simulators' crawls had left 34 files of some twenty apps in one
    apps/Documents there, one app's settings.dat over another's; in an app of
    its own the directory is the system's, and nothing was saved at all.

    **m32run --homelinks** writes each way as a guest does, through the C calls
    and through Foundation, and looks in the guest's Documents and beside the
    bundle.
    """
    print("\na path out of the bundle is in the guest's home")
    got = _homelinks()
    for line in _OUT_OF_THE_BUNDLE:
        check(line, got.get(line), ["1"])
    check("...of <bundle>/../Documents/x, by fopen and by writeToFile:",
          got.get("...of <bundle>/../Documents/x (1)"), ["1", "1"])
    check("a file's path or URL is known by the keyword, and an index path or a key path is none",
          got.get("selectors that take a path"), ['"11111100000"'])


@tier("local")
def check_the_devices_data_directories_say_how_much_room_there_is() -> None:
    """A question about the file system of /var/mobile is answered for the home's.

    Every device had /var, /var/mobile and Media, Library and Applications
    under it, on the data partition mounted at /private/var. An app asks one
    how much room is left before it unpacks what it downloaded:
    [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/var/mobile"
    error:nil], then NSFileSystemFreeSize. Neither a Mac nor the simulator's
    root has the directory, the answer was nil, the free size of nil is zero,
    and the guest waited for room it would never be told of.

    **m32run --homelinks** asks as a guest does: statfs answers 0 with the
    data partition's mount and the home's numbers, and the file manager, under
    both of its names, a dictionary with a free size. /var is the host's own to
    answer, and a directory no device had is not there.
    """
    print("\nthe device's data directories say how much room there is")
    got = _homelinks()
    check("statfs of /var/mobile and its like is the data partition's, with numbers",
          (got.get("statfs of /var/mobile"), got.get("...of /private/var/mobile/Media/"),
           got.get("...of /var/mobile/Applications")),
          (['"/private/var, with blocks"'],) * 3)
    check("...of /var, which the host has, as it was",
          got.get("...of /var"), ['"/private/var, with blocks"'])
    check("...and of a directory no device had, ENOENT",
          got.get("...of /var/mobile/Nowhere"), ['"errno 2"', '"nil"'])
    check("the file manager answers a free size for them, under both of its names",
          (got.get("the file system of /var/mobile"),
           got.get("...of /private/var/mobile/Library"), got.get("...by its 2008 name")),
          (['"a free size"'],) * 3)
    src = read_source("core/src/bridge/libc_bridge.mm")
    k = src.index("bool deviceDataDirectory(const std::string& path, std::string* out) {")
    body = src[k:src.index("\n}\n", k)]
    check("...only for the five directories, and only where the host has none",
          ('"/var", "/var/mobile", "/var/mobile/Media", "/var/mobile/Library",' in body,
           '"/var/mobile/Applications",' in body,
           "if (::stat((guestSystemPath(path, &sys) ? sys : path).c_str(), &st) == 0) return false;"
           in body),
          (True,) * 3)


_DEVICE_MEDIA = ("mkdir under DCIM (1)",
                 "...and a file in it is found (1)",
                 "...and the directory opens (1)",
                 "a constant path into it is moved (1)",
                 "...and one of two-byte units (1)",
                 "made on the constant, and listed (1)")


@tier("local")
def check_the_devices_media_directory_is_the_guests_own() -> None:
    """/var/mobile/Media is read as a directory of the guest's own, in C paths and in its constants.

    Every device had /var/mobile/Media with DCIM in it, and iPhone OS 2 let
    an app write there. One keeps its library under
    @"/var/mobile/Media/DCIM/": -createDirectoryAtPath:attributes:, a copy of
    each sample, -enumeratorAtPath:, and -objectAtIndex:0 of what it found.
    No host has the directory. Every step failed, the list was empty, and the
    index raised out of applicationDidFinishLaunching:.

    The guest's is Documents/data/<id>/Media, made with its DCIM the first
    time the guest names it. **m32run --homelinks** asks through the C calls
    (guestSystemPath and guestHomeFoldedPath), through a constant string laid
    out as a compiler lays one out and bound as an image's are, and then as
    the app does: a directory made on the constant and listed.
    /var/mobile/Library is not moved, nor a path that climbs out of Media,
    nor a name that only starts like it. IOS32_DEVICE_MEDIA=0 is the arm in
    which nothing is moved and every step fails as it did.
    """
    print("\nthe device's media directory is the guest's own")
    got = _homelinks()
    for line in _DEVICE_MEDIA:
        check(line, got.get(line), ["1"])
    check("/var/mobile/Library, a path out of Media and a longer name are not moved",
          (got.get("/var/mobile/Library stays away (1)"),
           got.get("...and no other constant is (1)")), (["1"], ["1"]))
    off = _homelinks(IOS32_DEVICE_MEDIA="0")
    check("IOS32_DEVICE_MEDIA=0: nothing is moved, and each step fails",
          [off.get(line) for line in _DEVICE_MEDIA], [["0"]] * len(_DEVICE_MEDIA))
    check("...and what was never moved is as it was",
          (off.get("/var/mobile/Library stays away (1)"),
           off.get("...and no other constant is (1)")), (["1"], ["1"]))
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("the switch is read in one place, which every path asks",
          (src.count('getenv("IOS32_DEVICE_MEDIA")'),
           src.count("if (guestDeviceMediaPath(path, out)) return true;"),
           read_source("core/src/bridge/objc_bridge.mm").count('"IOS32_DEVICE_MEDIA"')),
          (1, 2, 0))
    check("the switch is in docs/debugging.md",
          "`IOS32_DEVICE_MEDIA=0`" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("local")
def check_a_home_with_something_left_in_it_is_made_again() -> None:
    """A directory or a file where a link belongs is moved away and the link made.

    The home is one directory for every guest. When a guest's Documents link
    was gone and a directory stood in its place, the next launch gave up, and so
    did every launch after it on that simulator, for every guest, until a
    restart emptied the link directory.

    A launch that gives up is none: the guest would write where the launcher
    does, over what another one left there, and read that as its own.

    m32run --homelinks leaves a directory with files in it where the Documents
    link was and makes the home again: it is a home, the link is back, the
    files are in the guest's Documents, a name the guest already had is kept
    and the other put aside under "Left in home". What one guest left goes to
    that guest when another's launch finds it, and with no note of whose it
    was all of it is put aside. IOS32_HOME_RELINK=0 gives up as before.
    """
    print("\na home with something left in it is made again")
    lines = ("left a directory: a home still (1)",
             "...Documents is a link again (1)",
             "...what was left is in it (1)",
             "...nothing is written over (1)",
             "...the other is put aside (1)",
             "another guest's launch: a home (1)",
             "...to the guest that left it (1)",
             "...and the links are the new one's (1)",
             "nobody's: a home (1)",
             "...put aside whole (1)")
    got = _homelinks()
    for line in lines:
        check(line, got.get(line), ["1"])
    check("where there can be none, the launch is told what to say, and what stood there is left",
          (got.get("a file in its place"), got.get("...and no home (1)"), got.get("a home says nothing")),
          (["\"The folders for this app's data could not be made.\""], ["1"], ['""']))
    check("...a full disk as what it is", got.get("a full disk"), ['"There is not enough free space."'])
    strings = json.loads((ROOT / "ios32/Localizable.xcstrings").read_text())["strings"]
    check("...each in Japanese too", [bool(strings.get(said, {}).get("localizations", {}).get("ja")) for said in
                                     ("The folders for this app's data could not be made.",
                                      "There is not enough free space.")], [True, True])
    launch = read_source("core/host/guest_runtime.mm")
    at = launch.index("const std::string homeless = s->bridge->setGuestContainer(app.identifier.UTF8String);")
    check("...and no guest runs without one",
          ("if (error) *error = @(homeless.c_str());" in launch[at:at + 600], "return NO;" in launch[at:at + 600]),
          (True, True))
    off = _homelinks(IOS32_HOME_RELINK="0")
    check("IOS32_HOME_RELINK=0: the launch gives up, and the next, and the next",
          [off.get(line) for line in ("left a directory: a home still (1)",
                                      "...Documents is a link again (1)",
                                      "...what was left is in it (1)",
                                      "another guest's launch: a home (1)",
                                      "nobody's: a home (1)")],
          [["0"]] * 5)
    check("...with nothing written over even so",
          off.get("...nothing is written over (1)"), ["1"])
    src = read_source("core/src/bridge/objc_bridge.mm")
    home = src[src.index("std::string ObjCBridge::setGuestContainer(const std::string& bundle_id) {"):]
    home = home[:home.index("\n}\n")]
    check("the launch clears what is not a link before it says it cannot",
          ("if (!relinks || !clearHomeLeftover(fm, link, theirs, kept)) {" in home,
           'getenv("IOS32_HOME_RELINK")' in home,
           "NSString* was_for = whole ? ident : lastGuestOfHome(fm, container, home);" in home,
           '[ident writeToFile:[container stringByAppendingString:@".id"]' in home),
          (True, True, True, True))
    merge = src[src.index("void mergeLeftover(NSFileManager* fm, NSString* from, NSString* into,"):]
    merge = merge[:merge.index("\n}\n")]
    check("...and a name both have is put aside, never moved over the other",
          ("if (!theirs) {" in merge, "if (putAside(fm, item, aside)) ++count->aside;" in merge,
           "removeItemAtPath" in merge),
          (True, True, False))


def _uikitsound(root: str | None) -> tuple[dict[str, str], str]:
    """What `m32run --uikitsound` said, by label, and what it logged.

    `root` is what the run is told the iOS system volume is; None leaves it
    with this host's own root, which has no UISounds.
    """
    import os
    base = {k: v for k, v in os.environ.items()
            if k not in ("IPHONE_SIMULATOR_ROOT", "IOS32_SYSROOT")}
    if root is not None:
        base["IPHONE_SIMULATOR_ROOT"] = root
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--uikitsound", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --uikitsound failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a sound asked of UIKit's own bundle"):]
    return dict(re.findall(r'^  (\S.{0,44}?)\s\s+(\d+|".*")$', out, re.M)), r.stderr


@tier("local")
def check_uikits_bundle_answers_for_the_sounds_it_held() -> None:
    """UIKit's bundle, asked for Tock.aiff, answers with the system's click.

    UIKit.framework of the iPhone OS 2 and 3 years carried the keyboard's
    click as Tock.aiff, and an app that wanted it for its own buttons asked
    the framework's bundle: [[NSBundle bundleWithIdentifier:@"com.apple.UIKit"]
    pathForResource:@"Tock" ofType:@"aiff"], a file URL of the answer, and
    AudioServicesCreateSystemSoundID. Today's framework holds no sounds: the
    answer was nil, +fileURLWithPath: raised for it, and the app's launch
    ended there.

    The click is /System/Library/Audio/UISounds/Tock.caf now. m32run
    --uikitsound asks a bundle of that identifier as a guest does, with a
    system root of this check's making that has the file: the answer is that
    file's path under the root, which the guest's own fopen opens, by a path
    or a URL, with the type apart or in the name. A name the framework never
    held and the guest's own bundle answer nil, a file the bundle does hold
    is the bundle's own answer, and where the system has no such file the
    answer is the nil it was.
    """
    import struct
    import tempfile
    print("\nUIKit's bundle answers for the sounds it held")
    with tempfile.TemporaryDirectory(prefix="ios32-sysroot-") as made:
        # Resolved, as the path the run is handed back is compared as text.
        root = str(Path(made).resolve())
        sounds = Path(root) / "System/Library/Audio/UISounds"
        sounds.mkdir(parents=True)
        # A CAF of 64 frames of 16-bit silence: what the file is, to a reader.
        desc = struct.pack(">d4sIIIII", 44100.0, b"lpcm", 2, 2, 1, 1, 16)
        data = struct.pack(">I", 0) + bytes(128)
        (sounds / "Tock.caf").write_bytes(
            b"caff" + struct.pack(">HH", 1, 0) + b"desc" + struct.pack(">q", len(desc)) + desc
            + b"data" + struct.pack(">q", len(data)) + data)
        got, log = _uikitsound(root)
    for line in ("UIKit's bundle, by its identifier (1)",
                 "Tock.aiff: the system's click (1)",
                 "...which the guest's fopen opens (1)",
                 "...by a URL too (1)",
                 "...and with the type in the name (1)",
                 "a name UIKit never held: nil (1)",
                 "the guest's own bundle: nil (1)",
                 "a file it holds: its own answer (1)"):
        check(line, got.get(line), "1")
    check("...and it is said, with where the sound is now",
          "UIKit's bundle no longer holds Tock.aiff; answered with " + root +
          "/System/Library/Audio/UISounds/Tock.caf" in log, True)
    none, none_log = _uikitsound(None)
    check("a system with no such file: the bundle is found, and the answer is nil",
          (none.get("UIKit's bundle, by its identifier (1)"),
           none.get("Tock.aiff: the system's click (1)"), none.get("...or nil (1)"),
           "no longer holds" in none_log),
          ("1", "0", "1", False))
    src = read_source("core/src/bridge/libc_bridge.mm")
    fn = src[src.index("std::string eraUIKitSoundFile(const std::string& name, "
                       "const std::string& type) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the table is the names the corpus asks for, and the file is asked of the iOS root",
          ('{"Tock", "aiff", "Tock.caf"},' in fn,
           'std::string("/System/Library/Audio/UISounds/") + e.today' in fn,
           "systemRootPath(asked, &there);" in fn,
           "return ::access(there.c_str(), R_OK) == 0 ? there : std::string();" in fn),
          (True, True, True, True))
    objc = read_source("core/src/bridge/objc_bridge.mm")
    arm = objc[objc.index('isEqualToString:@"com.apple.UIKit"]) {'):]
    arm = arm[:arm.index("return result;")]
    check("the bundle is asked first, and only its nil is answered from the table",
          ("(id)[uikit pathForResource:name ofType:type];" in arm,
           "(id)[uikit URLForResource:name withExtension:type]" in arm,
           arm.index("pathForResource:name ofType:type]") < arm.index("if (!answer && name) {")
           < arm.index("eraUIKitSoundFile(")),
          (True, True, True))


def _retiredfont(**env: str) -> tuple[dict[str, str], str]:
    """What `m32run --retiredfont` said, by label, and what it logged."""
    import os
    base = {k: v for k, v in os.environ.items() if k != "IOS32_RETIRED_FONT_FILES"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--retiredfont", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0", **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --retiredfont failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a font file the system no longer has"):]
    return dict(re.findall(r'^  (\S.{0,44}?)\s\s+(\d+|".*")$', out, re.M)), r.stderr


_FONT_ANSWERED = ("fopen opens a font (1)",
                  "stat finds it (1)",
                  "...is the file's first face (1)",
                  "...glyph for glyph (1)")


@tier("local")
def check_a_retired_system_font_file_is_answered() -> None:
    """A font file today's system no longer has is answered with the face.

    An app of the iPhone OS 2 and 3 years that draws its own text opens the
    system's Japanese face by its path, /System/Library/Fonts/Cache/
    HiraginoKakuGothicProNW6.otf: a data provider over the URL and
    CGFontCreateWithDataProvider for the metrics and the drawing, and its own
    FreeType through fopen for the character map. Today's systems have no such
    file; the font came back NULL and the first string drawn read through it.

    The face is still on the system, inside a collection of another name.
    m32run --retiredfont asks as a guest does -- fopen, fread, stat, and the
    file URL as CGDataProviderCreateWithURL moves it -- and then asks the host
    what the two readers see: the font Core Graphics makes of the answer is
    the face the old file held, at the weight asked for, and it is the first
    face of the file, glyph for glyph, which is the face a FreeType given the
    path and face 0 reads. A file name the table does not have, the name
    outside the fonts directory and a path that climbs out of it are left as
    they are. IOS32_RETIRED_FONT_FILES=0 answers none of them.
    """
    print("\na retired system font file is answered")
    got, log = _retiredfont()
    for weight in ("W6", "W3"):
        for line in _FONT_ANSWERED:
            check(f"{weight}: {line}", got.get(f"{weight}: {line}"), "1")
        check(f"{weight}: the font CG makes of it is that face, at that weight",
              got.get(f"{weight}: the font CG makes of it"), f'"HiraKakuProN-{weight}"')
    check("a Latin face further into a collection is its file's first face too",
          (got.get("Helvetica Bold: the font CG makes of it"),
           got.get("Helvetica Bold: ...its file's first face (1)")),
          ('"Helvetica-Bold"', "1"))
    for line in ("the two weights are two files (1)",
                 "in the directory itself: answered (1)",
                 "a name of no such era: as it is (1)",
                 "...and it does not open (1)",
                 "outside the fonts directory: as it is (1)",
                 "climbing out of it: as it is (1)"):
        check(line, got.get(line), "1")
    check("each file is said once, with the face that answers",
          (log.count("HiraginoKakuGothicProNW6.otf is no longer on the system; "
                     "HiraKakuProN-W6 answers for it"),
           log.count("HiraginoKakuGothicProNW3.otf is no longer on the system; "
                     "HiraKakuProN-W3 answers for it")),
          (1, 1))
    off, off_log = _retiredfont(IOS32_RETIRED_FONT_FILES="0")
    check("IOS32_RETIRED_FONT_FILES=0: nothing opens, and CG makes no font",
          [off.get(f"{weight}: {line}") for weight in ("W6", "W3") for line in _FONT_ANSWERED] +
          [off.get(f"{weight}: the font CG makes of it") for weight in ("W6", "W3")],
          ["0"] * 8 + ['""'] * 2)
    check("...nothing is said, and what was left alone still is",
          ("is no longer on the system" in off_log,
           off.get("a name of no such era: as it is (1)"),
           off.get("outside the fonts directory: as it is (1)")),
          (False, "1", "1"))
    src = read_source("core/src/bridge/libc_bridge.mm")
    path = src[src.index("bool guestSystemPath(const std::string& path, std::string* out) {"):]
    path = path[:path.index("\n}\n")]
    check("the font file is asked about first, before the home and the iOS root",
          ("if (retiredSystemFontFile(path, out)) return true;" in path,
           0 <= path.find("retiredSystemFontFile(") < path.find("guestHomeFoldedPath(")),
          (True, True))
    font = src[src.index("bool retiredSystemFontFile(const std::string& path, std::string* out) {"):]
    font = font[:font.index("\n}\n")]
    check("only under the fonts directory, only a name in the table, only a file not there",
          ('static const char kFonts[] = "/System/Library/Fonts/";' in font,
           "if (path.compare(0, sizeof kFonts - 1, kFonts) != 0) return false;" in font,
           "if (!era) return false;" in font,
           "systemRootPath(path, &there);" in font,
           "if (::access(there.c_str(), F_OK) == 0) return false;" in font,
           'getenv("IOS32_RETIRED_FONT_FILES")' in font),
          (True, True, True, True, True, True))
    first = src[src.index(
        "std::string fileWithFaceFirst(const std::string& file, const char* postscript) {"):]
    first = first[:first.index("\n}\n")]
    check("a collection is answered as it is only where the face is its first",
          ('if (memcmp(bytes, "ttcf", 4) != 0) return file;' in first,
           "if (index == 0) return file;" in first,
           "return writeOneFace(bytes, size, face, to) ? to : std::string();" in first),
          (True, True, True))
    cg = read_source("core/src/bridge/cg_bridge.mm")
    arm = cg[cg.index('if (sym == "_CGDataProviderCreateWithURL") {'):]
    arm = arm[:arm.index("return true;")]
    url = src[src.index("void* guestSystemFileURL(const void* url) {"):]
    url = url[:url.index("\n}\n")]
    check("a data provider's file URL is read where fopen reads the path",
          ("auto moved = static_cast<CFURLRef>(guestSystemFileURL(url));" in arm,
           "CGDataProviderCreateWithURL(moved ? moved : url)" in arm,
           "!guestSystemPath(reinterpret_cast<const char*>(path), &sys))" in url),
          (True, True, True))
    check("the switch is in docs/debugging.md",
          "`IOS32_RETIRED_FONT_FILES=0`" in read_source("docs/debugging.md"), True)
