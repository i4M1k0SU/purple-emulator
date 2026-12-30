// Part of core/host/guest_runtime.mm: the apps on this device: where they are kept, their mods and fonts, what a bundle says of itself, the libraries it links, and what a failed build is called.
// What to call an app on this device.
//
// Where a person puts their own apps.
//
// Documents because it is the only directory they can reach: the Files app and
// USB see that one and nothing else. `apps` beside `data` rather than at the
// top of it, because that same Documents is where every guest's own Documents
// has to live too -- one directory that means both is one where a guest can
// drop a bundle into the list of apps.
//
// In a standalone app, the directory its one app is in: the catalog then lists
// that app and no other. See host_places.mm.
NSString* userAppsRoot() {
    if (NSString* theApps = standaloneAppsRoot()) return theApps;
    return [hostStore() stringByAppendingPathComponent:@"apps"];
}

// Where a person puts files that stand in for an app's own.
//
// Beside `apps` and `data` for the same reason those are there: Documents is
// the only directory the Files app and USB can reach, so anything a person is
// meant to put somewhere has to be under it. One directory per bundle id, the
// way `data` is, and inside it `app`, `Documents` and `Library` -- the three
// places an app of this era reads from. See moddedBundlePath for the first and
// applyWritableMods for the other two.
NSString* userModsRoot() {
    return [hostStore() stringByAppendingPathComponent:@"mods"];
}

// Where converted images are kept: `images` inside Documents, beside `apps`,
// one directory per bundle. See image_store.mm.
//
// Outside the bundle, so that the only thing called X.app anywhere is the app
// a person put there. An image inside it was a second and larger copy of the
// app's code in a form only this host reads: the Files app showed it inside
// the app, a copy of the bundle carried it off the phone, and a guest that
// listed its own bundle met a file it never shipped.
NSString* userImagesRoot() {
    return [hostStore() stringByAppendingPathComponent:@"images"];
}

// What an app's image directory is called: `X_app` for `X.app`. Not `X.app`,
// which would be a second directory of that name that is not the app. The
// mapping is one to one, since only the trailing `.app` is replaced.
NSString* imageDirectoryName(NSString* bundle_name) {
    NSString* stem = [bundle_name.pathExtension isEqualToString:@"app"]
                         ? bundle_name.stringByDeletingPathExtension
                         : bundle_name;
    return [stem stringByAppendingString:@"_app"];
}

// images/X_app for the bundle at `bundle_dir`, and the app's image inside it.
// Its libraries' images are links in images/X_app/Frameworks.
NSString* imageDirectoryFor(NSString* bundle_dir) {
    return [userImagesRoot()
        stringByAppendingPathComponent:imageDirectoryName(bundle_dir.lastPathComponent)];
}

NSString* imagePathFor(NSString* bundle_dir) {
    return [imageDirectoryFor(bundle_dir) stringByAppendingPathComponent:@"guest.i32"];
}

// The dylibs a person wants loaded into an app that never asked for them.
//
// `mods/<id>/dylib`, beside the `app`, `Documents` and `Library` above -- the
// fourth thing a person can put somewhere and have the guest find. Anything
// with a .dylib extension in it is loaded, in plain alphabetical order, ahead
// of the app's own libraries.
//
// Ahead is the whole of what makes it an injection rather than an addition.
// The loader builds one table of everything the libraries export and asks it
// for every import in every image -- the app's, and the libraries' own -- and
// the first definition of a name wins. A dylib at the front of the list
// therefore stands in front of the app's own Frameworks *and* in front of
// anything they would have resolved to, which is what an interposing library
// is for. Alphabetical because a person putting two of them in has to be able
// to say which goes first, and a name is the only handle they have.
//
// Their +load methods and constructors are run before those of the app's own
// libraries, and the app's, which is the other half of making this an
// injection (Loader::beginnings). A stop in one is logged and the launch
// carries on, the way a stop in the app's own is.
NSString* userModsDylibDirectory(NSString* identifier) {
    if (!identifier.length) return nil;
    return [[userModsRoot() stringByAppendingPathComponent:identifier]
        stringByAppendingPathComponent:@"dylib"];
}

// The dylibs in a directory, in the order they are loaded.
static NSArray<NSString*>* dylibsIn(NSString* directory) {
    NSArray<NSString*>* files =
        [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil]
            sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString*>* dylibs = [NSMutableArray array];
    for (NSString* file in files) {
        if ([file.pathExtension isEqualToString:@"dylib"])
            [dylibs addObject:[directory stringByAppendingPathComponent:file]];
    }
    return dylibs;
}

#if IOS32_ADDON
// The tweaks the jailbreak has installed for this app, as packages: the
// directory its own loader reads, by the filter each brings. See
// tweak/standalone/Tweaks.swift.
static NSArray<NSString*>* jailbreakTweaks(NSString* directory, NSString* identifier) {
    // The add-on's page in the Settings app, for an app one of them breaks.
    if ([hostDefaults() boolForKey:@"addon.withoutTweaks"]) {
        logf("ios32: tweaks: left out, as the add-on's page says");
        return @[];
    }
    NSDictionary* info = [NSDictionary
        dictionaryWithContentsOfFile:[directory stringByAppendingPathComponent:@"Info.plist"]];
    NSString* executable = info[@"CFBundleExecutable"];
    const char* const tweaks =
        PurpleAddonRootPath ? PurpleAddonRootPath("/Library/MobileSubstrate/DynamicLibraries") : nullptr;
    if (!tweaks) {
        logf("ios32: tweaks: none, as nobody has said where the jailbreak's files are");
        return @[];
    }
    return [PurpleTweaks installedIn:@(tweaks)
                          identifier:identifier
                          executable:[executable isKindOfClass:NSString.class] ? executable : @""
                                 say:^(NSString* words) { logf("ios32: tweaks: %s", words.UTF8String); }];
}
#endif

// The directory to hand the guest as its bundle: its own, or a merged one.
//
// Merged by building a tree of symbolic links rather than by intercepting the
// opens. An app of this era reaches its resources three or four different
// ways -- -[NSBundle pathForResource:ofType:], a path it built itself out of
// -resourcePath, a relative fopen after a chdir, a C string it assembled from
// pieces -- and only some of those pass through anything this bridge can put a
// hook in. A directory that already *is* the merged answer needs no hook at
// all: every one of those routes resolves through the filesystem, and the
// filesystem has been told.
//
// Rebuilt on every launch, because a person editing a mod expects the next
// launch to show it, and because a link into a file that has since been
// deleted is worse than no link. The whole of it is links, so it costs a
// directory entry per file and no bytes.
//
// The overlay's own last component keeps the app's name, because
// setGuestBundlePath derives the guest's one-character link from it -- so an
// app gets the same character whether or not it has a mod, and a path it saved
// last time still means what it meant.
//
// The same tree is also how an iPad app's bundle is read as an iPad reads it;
// see namesOnThisDevice. That needs no mod, and an app can have both.
bool guestIsPadOnly(NSString* directory);

// Where a device modifier sits in a file name, or NSNotFound.
//
// The modifier is the last thing before the extension -- `name~ipad.png`,
// `name@2x~ipad.png`, `name~ipad.nib` -- or the end of a name that has none.
// Anywhere else the same letters are part of the name.
static NSRange deviceModifier(NSString* name, NSString* modifier) {
    const NSRange r = [name rangeOfString:modifier options:NSBackwardsSearch];
    if (r.location == NSNotFound || r.location == 0) return NSMakeRange(NSNotFound, 0);
    const NSUInteger end = NSMaxRange(r);
    if (end != name.length && [name characterAtIndex:end] != '.')
        return NSMakeRange(NSNotFound, 0);
    return r;
}

// The names an entry of the bundle goes by in the overlay.
//
// A bundle can carry a resource once per device -- `X~ipad.png` beside
// `X~iphone.png` beside a plain `X.png` -- and Foundation chooses between them
// by the device it is running on, below every route a guest has to it:
// -pathForResource:ofType:, UIKit loading a controller's nib, +imageNamed:.
// This device is a phone, so it takes `~iphone` first and never reads `~ipad`
// at all. An iPad app is told it is on an iPad, and its bundle was put
// together for one.
//
// An iPad-only app may still ship `~iphone` nibs from the universal project it
// came out of. Loaded here, such a nib is the phone's layout, with an outlet
// that the iPad's controller has no ivar for -- the decode raised, and the
// screen came up black and stayed so. An app can be the other way round: every
// one of its texture atlases `atlas~ipad.png` with no plain twin, and on a phone
// a lookup for `atlas.png` finds nothing.
//
// So for an iPad app the phone's name is the iPad's: a `~ipad` entry is linked
// under its own name and under the `~iphone` one, which is the name this
// device looks for first, and a `~iphone` entry the app shipped is left out --
// an iPad would never have read it, and with it gone the plain file is what
// answers, as it did there.
//
// Asked of the bundle -- guestIsPadOnly -- and not of the device the guest is
// told it is on, guestRunsAsPad, because the question is what the host's
// Foundation will read, and only a phone's reads the wrong device's names. On
// an iPad Foundation takes `~ipad` first and never reads `~iphone`, which is
// what this tree does: a universal app told it is on an iPad needs none of it,
// and an iPad-only app gets a tree that changes nothing Foundation would have
// read, built as it always was.
static NSArray<NSString*>* namesOnThisDevice(NSString* name, bool pad) {
    if (!pad) return @[ name ];
    if (deviceModifier(name, @"~iphone").location != NSNotFound) return @[];
    const NSRange r = deviceModifier(name, @"~ipad");
    if (r.location == NSNotFound) return @[ name ];
    return @[ name, [name stringByReplacingCharactersInRange:r withString:@"~iphone"] ];
}

// Whether anything in a bundle is named for one device.
static bool bundleNamesADevice(NSString* directory) {
    for (NSString* rel in [NSFileManager.defaultManager enumeratorAtPath:directory]) {
        NSString* name = rel.lastPathComponent;
        if (deviceModifier(name, @"~ipad").location != NSNotFound ||
            deviceModifier(name, @"~iphone").location != NSNotFound)
            return true;
    }
    return false;
}

// Where the bundle overlays are, each under its app's identifier.
NSString* bundleOverlaysRoot() {
    return [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES)[0]
        stringByAppendingPathComponent:@"overlays"];
}

// Where an app's bundle overlay is built: Library/overlays/<identifier>. One
// place, because the launch that builds it and the removal of the app both
// have to name it.
NSString* bundleOverlayRoot(NSString* identifier) {
    return [bundleOverlaysRoot() stringByAppendingPathComponent:identifier];
}

NSString* moddedBundlePath(Ios32AppEntry* app) {
    if (!app || !app.identifier.length) return app.directory;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* mod = [[[userModsRoot() stringByAppendingPathComponent:app.identifier]
        stringByAppendingPathComponent:@"app"] stringByStandardizingPath];
    BOOL dir = NO;
    NSArray<NSString*>* over = [fm fileExistsAtPath:mod isDirectory:&dir] && dir
                                   ? [fm contentsOfDirectoryAtPath:mod error:nil]
                                   : nil;
    const bool modded = over.count > 0;
    const bool pad = guestIsPadOnly(app.directory) && bundleNamesADevice(app.directory);
    // The last launch's overlay goes before anything is decided, and not only
    // when another is about to be built over it: an app whose mod has been
    // taken away runs from its own bundle, and the overlay it no longer needs
    // would otherwise stay -- every file of it a second name, which keeps the
    // file's bytes on the disk after the app itself is replaced or removed.
    NSString* root = bundleOverlayRoot(app.identifier);
    [fm removeItemAtPath:root error:nil];
    if (!modded && !pad) return app.directory;

    NSString* into = [root stringByAppendingPathComponent:app.directory.lastPathComponent];
    NSError* err = nil;
    if (![fm createDirectoryAtPath:into
        withIntermediateDirectories:YES
                         attributes:nil
                              error:&err]) {
        logf("ios32: could not make the bundle overlay (%s); the app runs from its own",
             err.localizedDescription.UTF8String);
        return app.directory;
    }

    // One entry at a time, so that a directory the mod only adds a file to
    // keeps everything else the app shipped. Copying the directory and then
    // overwriting would work too and would cost the whole bundle in bytes.
    __block NSUInteger linked = 0, replaced = 0, added = 0, renamed = 0, set_aside = 0;
    __block NSUInteger by_link = 0;
    void (^merge)(NSString*, NSString*) = ^(NSString* from, NSString* rel) {
        for (NSString* name in [fm contentsOfDirectoryAtPath:from error:nil]) {
            NSArray<NSString*>* names = namesOnThisDevice(name, pad);
            if (!names.count) {
                if ([from hasPrefix:app.directory]) ++set_aside;
                continue;
            }
            NSString* sub = rel.length ? [rel stringByAppendingPathComponent:name] : name;
            NSString* real = [app.directory stringByAppendingPathComponent:sub];
            NSString* mine = [mod stringByAppendingPathComponent:sub];
            BOOL is_dir = NO;
            [fm fileExistsAtPath:[from stringByAppendingPathComponent:name]
                     isDirectory:&is_dir];
            const BOOL mine_exists = [fm fileExistsAtPath:mine];
            for (NSUInteger i = 0; i < names.count; ++i) {
                NSString* shown = rel.length ? [rel stringByAppendingPathComponent:names[i]]
                                             : names[i];
                NSString* at = [into stringByAppendingPathComponent:shown];
                if ([fm fileExistsAtPath:at]) continue;  // the first pass got it
                if (i > 0) {
                    // The second name is a link to the first as the overlay
                    // has it, so a directory -- a nib is one -- is the merged
                    // one and not either side's alone.
                    NSString* first = [into stringByAppendingPathComponent:sub];
                    if (is_dir) {
                        [fm createSymbolicLinkAtPath:at withDestinationPath:first error:nil];
                    } else if (ObjCBridge::makeOverlayFileEntry(
                                   (mine_exists ? mine : real).fileSystemRepresentation,
                                   at.fileSystemRepresentation) == 's') {
                        // A file's second name is a name of the file, for the
                        // reason every file entry is one; see below.
                        ++by_link;
                    }
                    ++renamed;
                    continue;
                }
                if (is_dir) {
                    // A real directory rather than a link to one, so that the
                    // other side's files can be put beside these.
                    [fm createDirectoryAtPath:at
                  withIntermediateDirectories:YES
                                   attributes:nil
                                        error:nil];
                    continue;
                }
                // The file under another name -- a hard link -- and not a
                // symbolic link to it. A guest that lists a directory itself
                // is told what each entry is: readdir's d_type, lstat's mode,
                // the file manager's NSFileType. In its bundle on a device
                // every file was a regular file, and a guest's own lister
                // takes the regular files and the directories and passes over
                // anything else; an overlay of symbolic links was a bundle
                // with no files in it. A symbolic link only where the file
                // system will not make the name. See
                // ObjCBridge::makeOverlayFileEntry.
                if (ObjCBridge::makeOverlayFileEntry(
                        (mine_exists ? mine : real).fileSystemRepresentation,
                        at.fileSystemRepresentation) == 's')
                    ++by_link;
                if (!mine_exists) ++linked;
                else if ([fm fileExistsAtPath:real]) ++replaced;
                else ++added;
            }
        }
    };
    // The mod first, so that a directory it introduces exists before the app's
    // own tree is walked into it; then the app, which fills in everything the
    // mod did not speak for. Both walks recurse through the same block.
    void (^__block walk)(NSString*, NSString*);
    void (^__block walk_impl)(NSString*, NSString*) = ^(NSString* base, NSString* rel) {
        NSString* here = rel.length ? [base stringByAppendingPathComponent:rel] : base;
        merge(here, rel);
        for (NSString* name in [fm contentsOfDirectoryAtPath:here error:nil]) {
            BOOL is_dir = NO;
            [fm fileExistsAtPath:[here stringByAppendingPathComponent:name]
                     isDirectory:&is_dir];
            // Not into an entry the overlay leaves out: there is nothing of
            // it in the overlay to fill.
            if (is_dir && namesOnThisDevice(name, pad).count) {
                walk(base, rel.length ? [rel stringByAppendingPathComponent:name] : name);
            }
        }
    };
    walk = walk_impl;
    walk(mod, @"");
    walk(app.directory, @"");

    if (modded) {
        logf("ios32: mod overlay for %s: %lu replaced, %lu added, %lu from the app",
             app.identifier.UTF8String, (unsigned long)replaced, (unsigned long)added,
             (unsigned long)linked);
    }
    if (pad) {
        logf("ios32: an iPad app's bundle read as an iPad reads it: %lu resource(s) named "
             "for the iPad also answer to the phone's name, %lu named for the phone left out",
             (unsigned long)renamed, (unsigned long)set_aside);
    }
    if (by_link) {
        logf("ios32: %lu file(s) of the bundle overlay are symbolic links: the file system "
             "would not give them a second name",
             (unsigned long)by_link);
    }
    return into;
}

// A person's files put into the guest's own Documents, before it looks.
//
// The `app` half of a mod is a tree of links because a bundle is read-only:
// nothing the guest does can write through one. Documents is the opposite --
// it is the directory the guest writes -- and a link there would carry the
// guest's writes into the person's mod and change it. So this half copies.
//
// Copying has a consequence worth being plain about: a file the mod names is
// put back the way the mod has it on every launch, so whatever the guest wrote
// over it last time is gone. That is what replacing a file means, and it is
// the behaviour for the case this exists to serve -- a guest that stages its
// pictures and sounds into Documents on first run and reads them from there
// ever after, so `app` alone cannot reach them. Everything the mod does not
// name is left exactly as the guest left it.
//
// Only when the contents differ, because these are megabytes and a launch
// should not pay for them twice.
//
// Size and modification date rather than the contents. -contentsEqualAtPath:
// reads *both* files whole, which is the one thing this was written to avoid
// and is what it did instead: a person with 416 DLC files in mods, 1.75 GB of
// them, paid three and a half gigabytes of reading on every launch to be told
// that nothing had changed. That was thirty seconds of the launch, second and
// tenth alike.
//
// The pair is what every file sync compares and it is enough here for the same
// reason: a mod file is put there by a person, and a person replacing one
// changes its date. The destination's date is set from the source's after a
// copy rather than trusted to survive it, so that the next launch's comparison
// is against something this code wrote and not against whatever the copy
// happened to preserve.
static bool sameFile(NSFileManager* fm, NSString* src, NSString* dst) {
    NSDictionary* a = [fm attributesOfItemAtPath:src error:nil];
    NSDictionary* b = [fm attributesOfItemAtPath:dst error:nil];
    if (!a || !b) return false;
    if ([a fileSize] != [b fileSize]) return false;
    NSDate* ta = [a fileModificationDate];
    NSDate* tb = [b fileModificationDate];
    // A second of slack: some file systems keep whole seconds and some keep
    // nanoseconds, and a copy that crosses between them is not a change.
    return ta && tb && fabs([ta timeIntervalSinceDate:tb]) < 1.0;
}

// When the launch being logged started, so that every boot: line can say how
// far in it is. Zero outside a launch, which reads as "not timed".
CFAbsoluteTime g_boot_began = 0;

void bootf(const char* what) {
    if (g_boot_began <= 0) {
        logf("ios32: boot: %s", what);
        return;
    }
    logf("ios32: boot: %s (%.1fs in)", what,
         CFAbsoluteTimeGetCurrent() - g_boot_began);
}

void seedFromMod(NSString* from, NSString* into, NSUInteger* copied,
                 NSUInteger* kept) {
    NSFileManager* fm = NSFileManager.defaultManager;
    for (NSString* name in [fm contentsOfDirectoryAtPath:from error:nil]) {
        NSString* src = [from stringByAppendingPathComponent:name];
        NSString* dst = [into stringByAppendingPathComponent:name];
        BOOL is_dir = NO;
        if (![fm fileExistsAtPath:src isDirectory:&is_dir]) continue;
        if (is_dir) {
            [fm createDirectoryAtPath:dst
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
            seedFromMod(src, dst, copied, kept);
            continue;
        }
        if (sameFile(fm, src, dst)) {
            ++*kept;
            continue;
        }
        [fm removeItemAtPath:dst error:nil];
        NSError* err = nil;
        if ([fm copyItemAtPath:src toPath:dst error:&err]) {
            ++*copied;
            NSDictionary* a = [fm attributesOfItemAtPath:src error:nil];
            if (NSDate* when = [a fileModificationDate]) {
                [fm setAttributes:@{NSFileModificationDate : when}
                     ofItemAtPath:dst
                            error:nil];
            }
        } else {
            logf("ios32: could not put %s in place (%s)", name.UTF8String,
                 err.localizedDescription.UTF8String);
        }
    }
}

// Whether this app's mod directory is there, which is what the launcher's
// long-press menu asks before it offers to make one.
BOOL hasModDirectory(NSString* identifier) {
    if (!identifier.length) return NO;
    BOOL dir = NO;
    return [NSFileManager.defaultManager
               fileExistsAtPath:[userModsRoot() stringByAppendingPathComponent:identifier]
                    isDirectory:&dir] &&
           dir;
}

// The four directories a person puts a mod in, made when they ask for them.
//
// `data` appears on its own because the guest writes into it; a mod directory
// has nothing to make it appear, and an empty directory that has to be created
// by hand before it can be used is one nobody finds. So it is made -- but from
// the launcher's long-press menu ("Create mod folder"), not on every launch.
// Made on every launch, Documents/mods held an empty tree for every app ever
// opened, and a directory that lists everything says nothing about which apps
// somebody actually meant to change.
//
// `dylib` with the other three: a person told that a .dylib in mods/<id>/dylib
// is loaded goes looking for that directory, and one that is missing reads as
// the feature not existing.
//
// The halves are spelled as a phone spells them -- Documents and Library, the
// way the guest's own home has them.
BOOL makeModDirectory(NSString* identifier, NSString** error) {
    if (!identifier.length) {
        if (error) *error = @"the app has no bundle identifier";
        return NO;
    }
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* mine = [userModsRoot() stringByAppendingPathComponent:identifier];
    for (NSString* half in @[ @"app", @"Documents", @"Library", @"dylib" ]) {
        NSString* at = [mine stringByAppendingPathComponent:half];
        NSError* err = nil;
        if (![fm createDirectoryAtPath:at
           withIntermediateDirectories:YES
                            attributes:nil
                                 error:&err]) {
            logf("ios32: could not make %s (%s)", at.UTF8String,
                 err.localizedDescription.UTF8String);
            if (error) *error = err.localizedDescription;
            return NO;
        }
    }
    logf("ios32: made the mod directory for %s", identifier.UTF8String);
    return YES;
}

// The halves of a mod that land in a directory the guest writes, applied to
// the directories setGuestContainer has just made. Called after it, because
// there is nothing to copy into until they exist.
//
// Documents and Library both. They are named here the way setGuestContainer
// names them under `data`, and that is the point of the two schemes having one
// shape: `mods/<id>/Library` is put in front of `data/<id>/Library`, and the
// only difference between the two directories is which one a person is meant
// to edit. The bundle is a different problem and gets moddedBundlePath's.
//
// A mod is a replacement, so a file named by one is put back on every launch
// and whatever the guest wrote over it is gone -- see seedFromMod. That makes
// `mods` the wrong place for a person's own save or for the backup of a first
// run: those are the guest's own files rather than a stand-in for them, and
// they belong straight in `data`, where nothing puts them back and nothing
// takes them away.
void applyWritableMods(Ios32AppEntry* app) {
    if (!app || !app.identifier.length) return;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* mine = [userModsRoot() stringByAppendingPathComponent:app.identifier];
    // Where setGuestContainer put them; see its `layout`.
    NSString* data = guestDataDirectory(app.identifier);
    for (NSString* half in @[ @"Documents", @"Library" ]) {
        NSString* from = [mine stringByAppendingPathComponent:half];
        NSString* into = [data stringByAppendingPathComponent:half];
        BOOL dir = NO;
        if (![fm fileExistsAtPath:from isDirectory:&dir] || !dir) continue;
        if (![fm fileExistsAtPath:into isDirectory:&dir] || !dir) continue;
        NSUInteger copied = 0, kept = 0;
        const CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
        seedFromMod(from, into, &copied, &kept);
        const double took = (CFAbsoluteTimeGetCurrent() - began) * 1000;
        if (copied || kept) {
            logf("ios32: mod %s for %s: %lu put in place, %lu already matched "
                 "(%.0f ms)",
                 half.UTF8String, app.identifier.UTF8String,
                 (unsigned long)copied, (unsigned long)kept, took);
        }
    }
}

// The fonts the guest ships with itself, which nothing else in this process
// will ever register.
//
// iOS reads UIAppFonts out of the running application's Info.plist and
// registers what it names, once, before the first line of that application
// runs. The running application is the launcher, and the guest's list sits in
// a bundle iOS was never told about -- so the font manager has never heard of
// any of those names, +[UIFont fontWithName:size:] answers nil for every one
// of them, and an app that draws its own text through a name it has always
// been sure of gets nil back with nothing to say so. A guest that walks twelve
// bytes into that nil dies on its title screen; the last thing in its log is
// the fontWithName: itself.
//
// Registered for this process alone, and taken back before the next guest
// boots. The launcher runs app after app without restarting, two of them may
// ship a different file under the same family name, and a registration that
// outlived its app would answer for the wrong one -- the same shape as the
// class names and the short bundle link, which are already per-app for this
// reason.
NSMutableArray<NSURL*>* g_guest_fonts = nil;

void registerGuestFonts(NSString* bundle_path) {
    if (!g_guest_fonts) g_guest_fonts = [[NSMutableArray alloc] init];
    for (NSURL* url in g_guest_fonts) {
        CTFontManagerUnregisterFontsForURL((CFURLRef)url, kCTFontManagerScopeProcess,
                                           nullptr);
    }
    [g_guest_fonts removeAllObjects];
    if (!bundle_path.length) return;

    NSDictionary* info = [NSDictionary dictionaryWithContentsOfFile:
                             [bundle_path stringByAppendingPathComponent:@"Info.plist"]];
    NSArray* names = info[@"UIAppFonts"];
    if (![names isKindOfClass:NSArray.class]) return;

    NSUInteger done = 0, missing = 0, refused = 0;
    for (id name in names) {
        if (![name isKindOfClass:NSString.class] || ![name length]) continue;
        // The entry carries its own extension, and half the time there is not
        // one: these three are called prf01, prf02w07 and prf03w05, with no
        // suffix at all. So the name is joined to the bundle as it stands and
        // nothing is appended to it.
        NSString* path = [bundle_path stringByAppendingPathComponent:name];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            ++missing;
            continue;
        }
        NSURL* url = [NSURL fileURLWithPath:path];
        CFErrorRef error = nullptr;
        if (CTFontManagerRegisterFontsForURL((CFURLRef)url, kCTFontManagerScopeProcess,
                                             &error)) {
            [g_guest_fonts addObject:url];
            ++done;
        } else {
            // Named rather than counted, because the two reasons a font is
            // refused want different things done about them: a file that is
            // not a font at all is the app's own, and one that is already
            // registered is this process failing to let go of the last guest's.
            ++refused;
            if (refused <= 4) {
                logf("ios32: the guest's font %s would not register: %s",
                     [name UTF8String],
                     error ? [[(NSError*)error localizedDescription] UTF8String] : "?");
            }
        }
        if (error) CFRelease(error);
    }
    if (done || missing || refused) {
        logf("ios32: %lu of the guest's own fonts registered%s%s",
             (unsigned long)done,
             missing ? [[NSString stringWithFormat:@", %lu listed but not in the bundle",
                                                  (unsigned long)missing] UTF8String]
                     : "",
             refused ? [[NSString stringWithFormat:@", %lu refused",
                                                  (unsigned long)refused] UTF8String]
                     : "");
    }
}

// Whether that directory has changed since the catalog was taken.
//
// The scan is cheap but not free, and the launcher asks for the catalog every
// time it appears; this decides when the answer is stale. Each entry's name
// and modification time, plus its image's in images/X_app -- the image
// separately because it is not in the bundle, so building one does not touch
// the bundle directory's own time, and that is exactly the moment an app stops
// being unrunnable.
NSString* userAppsStamp(NSFileManager* fm, NSString* root) {
    NSMutableString* stamp = [NSMutableString string];
    for (NSString* name in [[fm contentsOfDirectoryAtPath:root error:nil]
                               sortedArrayUsingSelector:@selector(compare:)]) {
        NSString* dir = [root stringByAppendingPathComponent:name];
        for (NSString* p in @[dir, imagePathFor(dir)]) {
            NSDate* at = [fm attributesOfItemAtPath:p error:nil].fileModificationDate;
            [stamp appendFormat:@"%@:%f;", name, at.timeIntervalSinceReferenceDate];
        }
    }
    return stamp;
}

// What a .app calls itself, read the way a home screen would.
//
// The name in a bundle's Info.plist is frequently the developer's own -- the
// home screen has never shown a project's working name for the app --
// and the real one lives in a per-language .lproj. There used to be a second
// answer to this for staged apps, precomputed on a Mac into an app.json;
// nothing is staged now, so this is the only one, and it was always the better
// of the two: here the .lproj names are still files, so they are read at the
// one moment the device's languages are known. NSBundle would
// do this and decides it by the localisations the *host* declares -- which the
// launcher now has, ja and en, so its answer would be right for those two
// readers and wrong for every other. Reading the directory keeps a guest's
// title in the reader's own language whether or not the launcher speaks it.
//
// NSLocale.preferredLanguages is itself filtered that way (see the note at
// ObjCBridge's systemVersionOverride neighbours), so a phone set to a third
// language is offered ja and en here rather than its own. guestLproj reads
// AppleLanguages directly and is not filtered; this is the looser of the two
// on purpose -- a title is worth showing in an approximate language, and a
// resource bundle is not worth loading in one.
NSString* bundleTitle(NSString* dir, NSDictionary* info, NSString* fallback) {
    // Which directory here is which language, asked rather than spelled out.
    // A .lproj was named after the language in English when these apps were
    // written, and eleven of the bundles here still are, six of them with a
    // name in one: with a title in a Japanese.lproj and another in Info.plist,
    // a path built as `ja` and `.lproj` finds nothing and the
    // developer's own name is what gets shown -- which is what the phone this
    // is modelled on has never done.
    // +canonicalLanguageIdentifierFromString: is Apple's table for
    // that, and the same one CFBundle reads the directories with -- Japanese
    // is ja, English is en, Norwegian is nb -- and it settles the newer
    // spellings too, so zh_CN, zh-hans and en-gb are each recognised once
    // rather than in whichever form the app happened to use.
    //
    // A code can name more than one directory: an app can carry en.lproj and
    // English.lproj at the same time with a name in only the second. So
    // every directory a code means is kept, in the order the file system lists
    // them, and the first with something to say wins -- which is the answer a
    // device gives, since it looks for the file and not for the folder.
    NSMutableDictionary<NSString*, NSMutableArray<NSString*>*>* localisations =
        [NSMutableDictionary dictionary];
    for (NSString* entry in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir
                                                                               error:nil]
                                sortedArrayUsingSelector:@selector(compare:)]) {
        if (![entry.pathExtension isEqualToString:@"lproj"]) continue;
        NSString* stem = entry.stringByDeletingPathExtension;
        // A name the table has nothing to say about stands for itself, so a
        // directory is never made less findable than it was.
        NSString* code = [NSLocale canonicalLanguageIdentifierFromString:stem];
        if (!code.length) code = stem;
        if (!localisations[code]) localisations[code] = [NSMutableArray array];
        [localisations[code] addObject:entry];
    }

    for (NSString* language in NSLocale.preferredLanguages) {
        NSString* canonical = [NSLocale canonicalLanguageIdentifierFromString:language];
        if (!canonical.length) canonical = language;
        // "ja-JP" matches a ja.lproj, and the region is not always there.
        for (NSString* key in @[canonical, [canonical componentsSeparatedByString:@"-"][0]]) {
            for (NSString* entry in localisations[key]) {
                NSString* path = [dir stringByAppendingPathComponent:entry];
                NSDictionary* strings = [NSDictionary
                    dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:
                                                           @"InfoPlist.strings"]];
                NSString* name = strings[@"CFBundleDisplayName"] ?: strings[@"CFBundleName"];
                if ([name isKindOfClass:NSString.class] && name.length) return name;
            }
        }
    }
    for (NSString* key in @[@"CFBundleDisplayName", @"CFBundleName"]) {
        NSString* name = info[key];
        if ([name isKindOfClass:NSString.class] && name.length) return name;
    }
    return fallback;
}

// The icon a .app is known by.
//
// Three generations of spelling coexist in these bundles -- a single
// CFBundleIconFile from 2008, a flat CFBundleIconFiles list, and the
// CFBundleIcons dictionary -- and an app updated across those years carries
// all three. None of them ever mentions the scaled files, which sit beside the
// named one under a suffix, so the plist gives the names and the resolutions
// are tried sharpest first.
// What the app calls its own version.
//
// Read straight rather than through the .lproj lookup bundleTitle does: a
// version is a number, and an app that localised one would be saying something
// different in each language, which is not a thing anybody wants read back.
NSString* bundleVersion(NSDictionary* info) {
    for (NSString* key in @[@"CFBundleShortVersionString", @"CFBundleVersion"]) {
        NSString* v = info[key];
        if ([v isKindOfClass:NSString.class] && v.length) return v;
    }
    return nil;
}

NSString* bundleIcon(NSString* dir, NSDictionary* info) {
    NSMutableArray<NSString*>* names = [NSMutableArray array];
    id icons = info[@"CFBundleIcons"];
    id primary = [icons isKindOfClass:NSDictionary.class] ? icons[@"CFBundlePrimaryIcon"] : nil;
    for (id list in @[[primary isKindOfClass:NSDictionary.class]
                          ? (primary[@"CFBundleIconFiles"] ?: @[])
                          : @[],
                      info[@"CFBundleIconFiles"] ?: @[]]) {
        if ([list isKindOfClass:NSArray.class]) [names addObjectsFromArray:list];
    }
    if ([info[@"CFBundleIconFile"] isKindOfClass:NSString.class])
        [names addObject:info[@"CFBundleIconFile"]];
    // What an app that names none is called, which is most of the early ones:
    // the convention was the name itself.
    [names addObjectsFromArray:@[@"Icon", @"icon", @"AppIcon"]];

    NSFileManager* fm = NSFileManager.defaultManager;
    for (NSString* name in names) {
        if (![name isKindOfClass:NSString.class]) continue;
        NSString* stem = [name.pathExtension.lowercaseString isEqualToString:@"png"]
                             ? name.stringByDeletingPathExtension
                             : name;
        for (NSString* scale in @[@"@3x", @"@2x", @""]) {
            NSString* p = [dir stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"%@%@.png", stem, scale]];
            if ([fm fileExistsAtPath:p]) return p;
        }
    }
    return nil;
}

// The 32-bit Mach-O inside a .app.
//
// What CFBundleExecutable names, falling back to a file named after the bundle
// -- which is what the loader itself does, and the two differ often enough to
// matter. Either answer is only believed when it names a file that is really
// there, so a bundle carrying a stale name still converts.
NSString* bundleExecutable(NSString* dir) {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSDictionary* info = [NSDictionary
        dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"Info.plist"]];
    id named = info[@"CFBundleExecutable"];
    for (NSString* name in @[[named isKindOfClass:NSString.class] ? named : @"",
                             dir.lastPathComponent.stringByDeletingPathExtension]) {
        // A separator in the name would reach outside the bundle, and this one
        // is read out of a file a person copied in rather than out of ours.
        if (!name.length || [name rangeOfString:@"/"].location != NSNotFound) continue;
        NSString* p = [dir stringByAppendingPathComponent:name];
        BOOL is_dir = NO;
        if ([fm fileExistsAtPath:p isDirectory:&is_dir] && !is_dir) return p;
    }
    return nil;
}

// The libraries a Mach-O links, by install name, read straight out of its
// load commands: LC_LOAD_DYLIB and the weak, re-exported, lazy and upward
// kinds, from every 32-bit ARM slice of a fat file. dyld loads all of them
// before the app's first line, whether or not anything in the app binds to
// them -- see linkTheAppsFrameworks.
static std::vector<std::string> linkedLibraries(NSString* path) {
    std::vector<std::string> out;
    NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    const uint8_t* p = static_cast<const uint8_t*>(data.bytes);
    const size_t n = data.length;
    if (!p || n < 28) return out;
    auto le32 = [&](size_t at) -> uint32_t {
        uint32_t v = 0;
        if (at + 4 <= n) memcpy(&v, p + at, 4);
        return v;
    };
    auto be32 = [&](size_t at) { return __builtin_bswap32(le32(at)); };
    std::vector<size_t> slices;
    if (le32(0) == 0xBEBAFECAu) {  // FAT_MAGIC, read little-endian
        const uint32_t count = std::min<uint32_t>(be32(4), 16);
        for (uint32_t i = 0; i < count; ++i) {
            const size_t arch = 8 + i * 20;
            if (be32(arch) == 12) slices.push_back(be32(arch + 8));  // CPU_TYPE_ARM
        }
    } else {
        slices.push_back(0);
    }
    for (size_t base : slices) {
        if (le32(base) != 0xFEEDFACEu || le32(base + 4) != 12) continue;
        const uint32_t ncmds = std::min<uint32_t>(le32(base + 16), 4096);
        size_t at = base + 28;
        for (uint32_t i = 0; i < ncmds && at + 8 <= n; ++i) {
            const uint32_t cmd = le32(at), size = le32(at + 4);
            if (size < 8) break;
            const bool links = cmd == 0xC || cmd == 0x80000018u || cmd == 0x8000001Fu ||
                               cmd == 0x20 || cmd == 0x80000023u;
            const uint32_t name = le32(at + 8);
            if (links && name < size && at + size <= n) {
                const char* s = reinterpret_cast<const char*>(p + at + name);
                std::string lib(s, strnlen(s, size - name));
                if (std::find(out.begin(), out.end(), lib) == out.end()) out.push_back(lib);
            }
            at += size;
        }
    }
    return out;
}

// Every public framework the app links, loaded before its classes are bound.
//
// The bridge brings a library in when one of the app's binds names it (see
// ObjCBridge::loadImportLibrary), which is the whole of what an app that
// reaches a framework only by name never does. dyld loaded everything the
// load commands listed, so such an app found its classes there: a guest can
// link AdSupport and have its RevMob SDK ask NSClassFromString(@"ASIdentifier
// Manager") -- nil here, its advertising identifier nil, and the dictionary
// it was put in raised before the first screen. Public frameworks only: a
// private one an app of this era linked is not one to start on a guess.
static void linkTheAppsFrameworks(ios32::ObjCBridge& bridge, NSString* directory) {
    NSString* exe = bundleExecutable(directory);
    if (!exe) return;
    static const std::string kRoot = "/System/Library/Frameworks/";
    for (const std::string& lib : linkedLibraries(exe)) {
        if (lib.compare(0, kRoot.size(), kRoot) != 0) continue;
        const size_t slash = lib.rfind('/');
        bridge.loadImportLibrary(lib.substr(slash + 1), "the app's load commands");
    }
}

// What jetsam measures the process against.
//
// Not resident size: a mapped file that is still resident counts towards one
// and not the other, and the limit that ends an app on a phone is against
// this number. Sampled rather than read at the end, because the peak is in the
// middle of a call that does not return until it is finished.
uint64_t physFootprint() {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info),
                  &count) != KERN_SUCCESS)
        return 0;
    return info.phys_footprint;
}

// The same number at both ends of a session, because what a leak looks like is
// not how big one guest got but what the process still weighs once it has
// gone. Six launches of the same app should end where they started; a staircase
// is one session's worth of something being kept.
// The host heap beside it, because the two answer different questions: the
// footprint says how much the process is charged for and the heap says how
// much of that is this side's own allocations rather than a mapping or the
// guest's window. A staircase in both is something here not being freed; a
// staircase in only the first is a mapping.
// WebKit and JavaScriptCore, told before either starts how little of this
// process they may take for themselves.
//
// The launcher makes WKWebViews -- every guest UIWebView is one, see
// Ios32WebView -- and the first one brings both engines up *in this process*,
// beside the out-of-process content. What they reserve here they keep for the
// life of the process, and on a phone address space is what a run of apps
// runs out of first: measured on the simulator with vmmap, one web view
// reserved 736 MB of WebKit's own malloc zone, 192 MB of its metadata, 512 MB
// for JavaScriptCore's JIT and 512 MB of VM reservations, two gigabytes in
// all; on the phone one session that made one took the address space left
// from 3283 MB to 765 MB.
//
// Two switches both engines read from the environment when they start.
// `Malloc=1` puts WebKit's allocations on the system malloc, and the 900 MB
// of malloc zone and metadata go with it. `JSC_useJIT=0` keeps
// JavaScriptCore from reserving a JIT region; the only script this process
// ever runs is the conversion of a page's reply, and every page's own script
// runs in WebKit's content process, which does not inherit this environment.
// Measured with both: 640 MB in all where it was two gigabytes.
//
// A constructor rather than anywhere later, because neither engine reads the
// variable again once it has started. Without overwriting, so that a person
// debugging WebKit can still set either from outside.
//
// And a third, which the simulator could not have shown. JavaScriptCore
// reserves a heap for its Structures when it starts, sized by the platform:
// 512 MB on the simulator and on a phone before the A12, two gigabytes on an
// arm64e phone. So on the phone the 640 MB above was 2.2 GB, and it was the
// first session with a web view that paid it -- measured with the owners line
// below: "JavaScriptCore 2048 MB" beside the guest's window, and 1.3 GB left of
// the 7.6 the process started with. The sixth session of a run on 2026-10-12
// died inside libobjc when a 96-byte malloc came back null.
// `JSC_structureHeapSizeInKB` asks for the 512 MB every other device gets,
// which is far more than a process that only ever converts a page's reply will
// use.
__attribute__((constructor)) static void keepWebKitsReservationsSmall() {
    setenv("Malloc", "1", 0);
    setenv("JSC_useJIT", "0", 0);
    setenv("JSC_structureHeapSizeInKB", "524288", 0);
}

// The address space the process has left, and the longest single run of it.
//
// The second is what an image needs -- one private mapping, so one run -- and
// it is the number nothing in this log used to say. "mmap image (199 MB):
// Cannot allocate memory" arrived on the phone with the footprint at 790 MB
// and the host heap at 486, neither of which says whether a run of 199 MB was
// there to be had; see ImageRoom in image.cpp. Counted between the task's own
// bounds, so the gaps are the ones a mapping could actually be put in.
struct AddressRoom {
    uint64_t free = 0;
    uint64_t longest = 0;
};

AddressRoom addressRoom() {
    AddressRoom out;
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
                  reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV2_COUNT || info.max_address <= info.min_address) {
        return out;
    }
    const uint64_t end = info.max_address;
    uint64_t at = info.min_address;
    while (at < end) {
        vm_address_t addr = static_cast<vm_address_t>(at);
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t basic{};
        mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        const kern_return_t kr =
            vm_region_64(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                         reinterpret_cast<vm_region_info_t>(&basic), &n, &object);
        // Nothing mapped at or above `at` is the last gap, up to the end.
        const uint64_t next = kr == KERN_SUCCESS ? std::min<uint64_t>(addr, end) : end;
        if (next > at) {
            out.free += next - at;
            out.longest = std::max<uint64_t>(out.longest, next - at);
        }
        if (kr != KERN_SUCCESS || size == 0) break;
        at = static_cast<uint64_t>(addr) + size;
    }
    return out;
}

// Who holds the address space, by the tag the kernel keeps on each mapping.
//
// The free figure says the room is going and not where it went. A guest
// of a run died inside libobjc when a 96-byte malloc came back null: the
// sixth session of one process, with 777 MB left of the 7.6 GB it started
// with. All the log could say was that the first session had taken four
// gigabytes and the fourth session 2.3 more that never came back -- not
// whose they were. A mapping's tag is set by whoever made it -- libmalloc,
// WebKit's allocator, JavaScriptCore, IOSurface, this side for the guest's
// window and the image room -- and is the name vmmap prints beside it.
// Top-level entries only: the shared cache is one submap, and is counted as
// one. Between the task's own bounds, as the free figure is -- which on the
// phone are 450 GB apart, nearly all of it one guard (385 GB, which is how the
// limit is kept) and the shared cache (56 GB). Neither is room anything here
// could have, so both are left out and taken off the whole the line ends
// with: what is listed and what is free add up to it.
static const char* addressOwner(unsigned tag) {
    switch (tag) {
        case 0: return "untagged";
        case VM_MEMORY_MALLOC: case VM_MEMORY_MALLOC_SMALL: case VM_MEMORY_MALLOC_LARGE:
        case VM_MEMORY_MALLOC_HUGE: case VM_MEMORY_MALLOC_TINY:
        case VM_MEMORY_MALLOC_LARGE_REUSABLE: case VM_MEMORY_MALLOC_LARGE_REUSED:
        case VM_MEMORY_MALLOC_NANO: case VM_MEMORY_MALLOC_MEDIUM:
        case VM_MEMORY_MALLOC_PROB_GUARD:
            return "malloc";
        case VM_MEMORY_STACK: return "stacks";
        case VM_MEMORY_GUARD: return "guards";
        case VM_MEMORY_LAYERKIT: return "Core Animation";
        case VM_MEMORY_CGIMAGE: return "CGImage";
        case VM_MEMORY_COREGRAPHICS: case VM_MEMORY_COREGRAPHICS_DATA:
        case VM_MEMORY_COREGRAPHICS_SHARED: case VM_MEMORY_COREGRAPHICS_FRAMEBUFFERS:
        case VM_MEMORY_COREGRAPHICS_BACKINGSTORES: case VM_MEMORY_COREGRAPHICS_XALLOC:
            return "CoreGraphics";
        case VM_MEMORY_TCMALLOC: return "WebKit malloc";
        case VM_MEMORY_JAVASCRIPT_CORE: return "JavaScriptCore";
        case VM_MEMORY_JAVASCRIPT_JIT_EXECUTABLE_ALLOCATOR:
        case VM_MEMORY_JAVASCRIPT_JIT_REGISTER_FILE:
            return "JavaScriptCore JIT";
        case VM_MEMORY_WEBCORE_PURGEABLE_BUFFERS: return "WebCore";
        case VM_MEMORY_DYLD: case VM_MEMORY_DYLD_MALLOC: return "dyld";
        case VM_MEMORY_IMAGEIO: return "ImageIO";
        case VM_MEMORY_LIBDISPATCH: return "libdispatch";
        case VM_MEMORY_SWIFT_RUNTIME: case VM_MEMORY_SWIFT_METADATA: return "Swift";
        case VM_MEMORY_IOSURFACE: return "IOSurface";
        case VM_MEMORY_AUDIO: return "audio";
        case VM_MEMORY_IOACCELERATOR: return "IOAccelerator";
        case VM_MEMORY_APPLICATION_SPECIFIC_1: return "guest window";
        case VM_MEMORY_APPLICATION_SPECIFIC_2: return "image room";
        default: return nullptr;
    }
}

std::string addressOwners() {
    task_vm_info_data_t vm{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm),
                  &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV2_COUNT || vm.max_address <= vm.min_address) {
        return "nobody this can name";
    }
    const uint64_t lo = vm.min_address, hi = vm.max_address;
    std::map<std::string, uint64_t> held;
    vm_address_t addr = static_cast<vm_address_t>(lo);
    for (;;) {
        vm_size_t size = 0;
        natural_t depth = 0;
        vm_region_submap_info_data_64_t info{};
        mach_msg_type_number_t n = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &addr, &size, &depth,
                                 reinterpret_cast<vm_region_recurse_info_t>(&info),
                                 &n) != KERN_SUCCESS || size == 0 || addr >= hi) {
            break;
        }
        const uint64_t from = std::max<uint64_t>(addr, lo);
        const uint64_t to = std::min<uint64_t>(static_cast<uint64_t>(addr) + size, hi);
        const char* name = info.is_submap ? "shared cache" : addressOwner(info.user_tag);
        if (to > from) held[name ? name : "tag " + std::to_string(info.user_tag)] += to - from;
        addr += size;
    }
    uint64_t whole = hi - lo;
    std::vector<std::pair<uint64_t, std::string>> most;
    for (const auto& [name, bytes] : held) {
        if (name == "guards" || name == "shared cache") {
            whole -= bytes;
            continue;
        }
        most.emplace_back(bytes, name);
    }
    std::sort(most.rbegin(), most.rend());
    std::string out;
    size_t shown = 0;
    for (const auto& [bytes, name] : most) {
        if (bytes < (16ull << 20) || shown == 12) break;
        if (shown++) out += ", ";
        out += name + " " + std::to_string(bytes >> 20) + " MB";
    }
    return out + " (of the " + std::to_string(whole >> 20) + " MB it may map)";
}

void logFootprint(const char* when) {
    malloc_statistics_t heap{};
    malloc_zone_statistics(malloc_default_zone(), &heap);
    const AddressRoom room = addressRoom();
    logf("ios32: footprint %llu MB, host heap %llu MB %s; address space "
         "%llu MB free, the longest run %llu MB",
         static_cast<unsigned long long>(physFootprint() >> 20),
         static_cast<unsigned long long>(heap.size_in_use >> 20), when,
         static_cast<unsigned long long>(room.free >> 20),
         static_cast<unsigned long long>(room.longest >> 20));
    logf("ios32:   the address space is held by %s", addressOwners().c_str());
}

// The footprint again, once the stopped session's threads have finished.
//
// A guest thread that does not stop within the three seconds the stop waits is
// left to finish on its own, and what it finishes with is its autorelease
// pool: everything the thread autoreleased in its life is given back there.
// "after stopping" read in the middle of that is neither what the session
// held nor what it left -- a guest's render thread was still giving back
// gigabytes, and the line said 18 to 60 per cent of the figure before it,
// differently every run. So where a thread is still going the line is said
// to be early, and the footprint is read again when the last has finished --
// or after half a minute, with how many have not. A launch may have come by
// then; the count is only of threads a stop left behind, so the line is still
// about them, and the next session's heap is in it as it is in that
// session's own lines.
void footprintOnceGuestThreadsFinish() {
    const uint32_t running = ios32::ObjCBridge::threadsLeftToFinish();
    if (!running) return;
    logf("ios32:   ...read while %u of the stopped guest's threads %s still finishing; "
         "read again when %s done",
         running, running == 1 ? "was" : "were", running == 1 ? "it is" : "they are");
    struct Poll {
        static void again(int tries_left) {
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
                  const uint32_t left = ios32::ObjCBridge::threadsLeftToFinish();
                  if (!left) {
                      logFootprint("after the stopped guest's threads finished");
                  } else if (tries_left <= 0) {
                      char when[96];
                      snprintf(when, sizeof when,
                               "with %u of the stopped guest's threads still not finished "
                               "after 30 s",
                               left);
                      logFootprint(when);
                  } else {
                      again(tries_left - 1);
                  }
                });
        }
    };
    Poll::again(120);
}

// The builder's progress, forwarded to the launcher's block.
//
// Called from the build thread every 8192 instructions, twice over the whole
// app -- once to disassemble and once to lower -- which for the largest app
// staged is some nine hundred times. Coalesced to whole percent, because a bar
// cannot show more and each one crosses to the main thread.
//
// The block is held unretained: the block that runs the build captures it, and
// that one is on the heap for as long as this object exists.
struct BlockProgress {
    void (^sink)(NSString*, float) = nil;
    std::string stage;
    int percent = -1;
    uint64_t peak = 0;

    // What ios32_image_build is handed, with the object as its context.
    static void told(void* ctx, const uint8_t* stage, size_t stage_len, float fraction) noexcept {
        static_cast<BlockProgress*>(ctx)->update(
            std::string(reinterpret_cast<const char*>(stage), stage_len).c_str(), fraction);
    }

    void update(const char* s, float fraction) {
        uint64_t now = physFootprint();
        if (now > peak) peak = now;
        int whole = static_cast<int>(fraction * 100.0f);
        if (stage == s && whole == percent) return;
        stage = s;
        percent = whole;
        if (!sink) return;
        // Copied to a local first, so that the block below captures the block
        // and not `this`. This object is on the build thread's stack, and the
        // last tick of a build is still queued when that frame goes away --
        // reading the sink back out of it then is a call to whatever is left,
        // which is how it presented: a jump to address zero from the main
        // queue, with no frame of its own because the call was a tail call.
        void (^forward)(NSString*, float) = sink;
        NSString* label = @(s);
        dispatch_async(dispatch_get_main_queue(), ^{ forward(label, fraction); });
    }
};

// Which of the builder's rejections a failure is.
//
// By what it says, because that is the whole of its contract: it returns false
// and a sentence, and nothing else. The two phrases matched here are pinned by
// tests/run_tests.py, which builds a deliberately arm64-only container and a
// deliberately encrypted one and checks for them by name. Anything unrecognised
// still reaches the person with the builder's own line, which is written to be
// read -- so this decides whether there are better words, never whether there
// are any.
Ios32BuildFailure classifyBuildFailure(const std::string& err) {
    if (err.find("32-bit ARM slice") != std::string::npos ||
        err.find("64-bit Mach-O") != std::string::npos)
        return Ios32BuildFailureNotThirtyTwoBit;
    if (err.find("still encrypted") != std::string::npos)
        return Ios32BuildFailureEncrypted;
    return Ios32BuildFailureOther;
}

// The extractor's refusal as the launcher's. Exhaustive on purpose: both ends
// are ours, so a status added over there should stop the build here rather
// than arrive as a sentence nobody wrote. The numbers are the ones
// rust/crates/ios32-core/src/unzip.rs holds its enum to on its side.
static_assert(IOS32_UNZIP_OK == 0 && IOS32_UNZIP_NOT_A_ZIP == 1 && IOS32_UNZIP_CORRUPT == 2 &&
                  IOS32_UNZIP_ENCRYPTED == 3 && IOS32_UNZIP_UNSUPPORTED == 4 &&
                  IOS32_UNZIP_UNSAFE == 5 && IOS32_UNZIP_NO_PAYLOAD == 6 &&
                  IOS32_UNZIP_MANY_APPS == 7 && IOS32_UNZIP_OUT_OF_SPACE == 8 &&
                  IOS32_UNZIP_WRITE_FAILED == 9,
              "Ios32UnzipStatus has these numbers");
Ios32InstallFailure installFailure(int32_t s) {
    switch (static_cast<Ios32UnzipStatus>(s)) {
        case IOS32_UNZIP_OK: return Ios32InstallFailureNone;
        case IOS32_UNZIP_NOT_A_ZIP: return Ios32InstallFailureNotAZip;
        case IOS32_UNZIP_CORRUPT: return Ios32InstallFailureCorrupt;
        case IOS32_UNZIP_ENCRYPTED: return Ios32InstallFailureEncrypted;
        case IOS32_UNZIP_UNSUPPORTED: return Ios32InstallFailureUnsupported;
        case IOS32_UNZIP_UNSAFE: return Ios32InstallFailureUnsafe;
        case IOS32_UNZIP_NO_PAYLOAD: return Ios32InstallFailureNoPayload;
        case IOS32_UNZIP_MANY_APPS: return Ios32InstallFailureManyApps;
        case IOS32_UNZIP_OUT_OF_SPACE: return Ios32InstallFailureOutOfSpace;
        case IOS32_UNZIP_WRITE_FAILED: return Ios32InstallFailureWriteFailed;
    }
    return Ios32InstallFailureWriteFailed;
}

// The extraction's progress, forwarded to the launcher's block. Coalesced and
// held unretained for the same reasons as BlockProgress above, which it is
// otherwise a copy of; the two report different things and are wired to
// different bars, and folding them together would only mean a stage label that
// one of them has no use for.
struct BlockUnzipProgress {
    void (^sink)(float) = nil;
    int percent = -1;

    // What ios32_unzip_extract is handed, with the object as its context.
    static void told(void* ctx, float fraction) noexcept {
        static_cast<BlockUnzipProgress*>(ctx)->update(fraction);
    }

    void update(float fraction) {
        int whole = static_cast<int>(fraction * 100.0f);
        if (whole == percent) return;
        percent = whole;
        if (!sink) return;
        void (^forward)(float) = sink;
        dispatch_async(dispatch_get_main_queue(), ^{ forward(fraction); });
    }
};

// What the .app inside the archive may be called, as a file name.
//
// The name is chosen by the archive, and this is where it stops being a string
// and becomes a path. A separator would put the bundle somewhere else
// entirely, and a leading dot would install an app the Files app does not show
// -- neither is anything a real .ipa spells.
BOOL usableBundleName(NSString* name) {
    return name.length && [name rangeOfString:@"/"].location == NSNotFound &&
           ![name hasPrefix:@"."];
}

// Whether this is the copy iOS made for us rather than the person's own file.
//
// A document that is not opened in place is copied into Documents/Inbox, and
// that directory is inside the one the Files app publishes -- so a copy left
// there is a duplicate of a large file, in plain sight, that nobody asked for.
// The person's own .ipa sitting anywhere else in Documents is not ours to
// delete, so this asks about the one directory rather than about Documents.
BOOL isInboxCopy(NSURL* url) {
    NSString* documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                              NSUserDomainMask, YES)[0];
    NSString* inbox = [[documents stringByAppendingPathComponent:@"Inbox"]
        stringByStandardizingPath];
    return [[url.path stringByStandardizingPath] hasPrefix:
                [inbox stringByAppendingString:@"/"]];
}
