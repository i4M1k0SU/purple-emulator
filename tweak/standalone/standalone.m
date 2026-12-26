#import "standalone.h"

#import "sign.h"
#import "slices.h"

#include <limits.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const kDomain = @"PurpleStandalone";
// The program in the host's bundle that a standalone app is given for its own.
static NSString *const kStart = @"standalone-start";
// Where the app is, in the Info.plist of its bundle. The host reads it there
// (core/host/guest_runtime/host_places.mm).
static NSString *const kApp = @"PurpleAddonApp";

static NSError *said(StandaloneError code, NSString *words) {
    return [NSError errorWithDomain:kDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey : words}];
}

static NSDictionary *infoOf(NSString *bundle) {
    return [NSDictionary
        dictionaryWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Info.plist"]];
}

// As the kernel has it: /var is a link, and what an entitlement says of a path is
// held against the file's own.
static NSString *realPath(NSString *path) {
    char real[PATH_MAX];
    return realpath(path.fileSystemRepresentation, real) ? @(real) : nil;
}

BOOL StandaloneIsThirtyTwoBitOnly(NSString *app) {
    NSString *name = infoOf(app)[@"CFBundleExecutable"];
    if (![name isKindOfClass:NSString.class] || !name.length) return NO;
    return StandaloneCodeOf([app stringByAppendingPathComponent:name]) == StandaloneCodeThirtyTwoBit;
}

// What the system reads of an app and the host has no say in: who it is, how
// it is called and drawn on the home screen, what it opens, and what it may go
// on doing in the background.
static NSArray<NSString *> *identityKeys(void) {
    return @[
        @"CFBundleIdentifier", @"CFBundleName", @"CFBundleDisplayName", @"CFBundleVersion",
        @"CFBundleShortVersionString", @"CFBundleDevelopmentRegion", @"CFBundleLocalizations",
        @"CFBundleAllowMixedLocalizations", @"CFBundleIconFile", @"CFBundleIconFiles",
        @"CFBundleIcons", @"CFBundleIcons~ipad", @"UIPrerenderedIcon", @"CFBundleURLTypes",
        @"CFBundleDocumentTypes", @"UTExportedTypeDeclarations", @"UTImportedTypeDeclarations",
        @"LSApplicationQueriesSchemes", @"UIBackgroundModes", @"UIFileSharingEnabled",
        @"LSSupportsOpeningDocumentsInPlace", @"UISupportedExternalAccessoryProtocols",
        @"NSHumanReadableCopyright",
    ];
}

// What the system asks the person in, for each thing an app may ask for. The
// words are the app's, under the key or under the one that asked for the same
// thing before it; and the add-on's where the app has neither, since it is older
// than most of the keys and iOS ends a process that asks without one. The
// host's are the launcher's, which speaks of an app it started.
struct Purpose {
    __unsafe_unretained NSString *key, *elder, *english, *japanese;
};
static const struct Purpose kPurposes[] = {
    {@"NSCameraUsageDescription", nil, @"This app is trying to use the camera.",
     @"このアプリが、カメラを使用しようとしています。"},
    {@"NSMicrophoneUsageDescription", nil, @"This app is trying to use the microphone.",
     @"このアプリが、マイクを使用しようとしています。"},
    {@"NSLocationWhenInUseUsageDescription", @"NSLocationUsageDescription",
     @"This app is trying to get your current location.",
     @"このアプリが、現在地を取得しようとしています。"},
    {@"NSPhotoLibraryUsageDescription", nil, @"This app is trying to use your photo library.",
     @"このアプリが、写真ライブラリを使用しようとしています。"},
    {@"NSPhotoLibraryAddUsageDescription", @"NSPhotoLibraryUsageDescription",
     @"This app is trying to save a picture to your photo library.",
     @"このアプリが、写真ライブラリに画像を保存しようとしています。"},
    {@"NSContactsUsageDescription", nil, @"This app is trying to use your contacts.",
     @"このアプリが、連絡先を使用しようとしています。"},
    {@"NSCalendarsUsageDescription", nil, @"This app is trying to use your calendars.",
     @"このアプリが、カレンダーを使用しようとしています。"},
    {@"NSCalendarsFullAccessUsageDescription", @"NSCalendarsUsageDescription",
     @"This app is trying to use your calendars.",
     @"このアプリが、カレンダーを使用しようとしています。"},
    {@"NSRemindersUsageDescription", nil, @"This app is trying to use your reminders.",
     @"このアプリが、リマインダーを使用しようとしています。"},
    {@"NSRemindersFullAccessUsageDescription", @"NSRemindersUsageDescription",
     @"This app is trying to use your reminders.",
     @"このアプリが、リマインダーを使用しようとしています。"},
    {@"NSAppleMusicUsageDescription", nil, @"This app is trying to use your music library.",
     @"このアプリが、ミュージックライブラリを使用しようとしています。"},
    {@"NSBluetoothAlwaysUsageDescription", @"NSBluetoothPeripheralUsageDescription",
     @"This app is trying to use Bluetooth.", @"このアプリが、Bluetoothを使用しようとしています。"},
    {@"NSLocalNetworkUsageDescription", nil,
     @"This app is trying to connect to devices on your local network.",
     @"このアプリが、ローカルネットワーク上の機器に接続しようとしています。"},
    {@"NSFaceIDUsageDescription", nil, @"This app is trying to use Face ID.",
     @"このアプリが、Face IDを使用しようとしています。"},
};
static const size_t kPurposeCount = sizeof kPurposes / sizeof *kPurposes;

// The app's words for one of them, of its Info.plist or of a language's strings.
static NSString *appsWords(NSDictionary *from, const struct Purpose *purpose) {
    for (NSString *key in @[ purpose->key, purpose->elder ?: purpose->key ]) {
        id words = from[key];
        if ([words isKindOfClass:NSString.class] && [words length]) return words;
    }
    return nil;
}

NSDictionary *StandaloneInfo(NSDictionary *app, NSDictionary *host) {
    NSMutableDictionary *info = [host mutableCopy];
    // Taken away first: a key the app does not have is not to be the host's.
    // File sharing above all, which would show a person an app's Documents
    // the app never offered.
    [info removeObjectsForKeys:identityKeys()];
    for (NSString *key in identityKeys()) {
        if (app[key]) info[key] = app[key];
    }
    for (size_t i = 0; i < kPurposeCount; ++i)
        info[kPurposes[i].key] = appsWords(app, &kPurposes[i]) ?: kPurposes[i].english;
    // And for anything else the app has words for.
    [app enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        if ([key hasPrefix:@"NS"] && [key hasSuffix:@"UsageDescription"] &&
            [value isKindOfClass:NSString.class] && [value length]) {
            info[key] = value;
        }
    }];
    return info;
}

// The names a home screen icon may go by in the app's bundle, without scale
// or extension.
static NSArray<NSString *> *iconStems(NSDictionary *info) {
    NSMutableOrderedSet<NSString *> *stems = [NSMutableOrderedSet orderedSet];
    void (^take)(id) = ^(id name) {
        if (![name isKindOfClass:NSString.class] || ![name length]) return;
        NSString *stem = [[name pathExtension] caseInsensitiveCompare:@"png"] == NSOrderedSame
                             ? [name stringByDeletingPathExtension]
                             : name;
        if ([stem hasSuffix:@"@2x"] || [stem hasSuffix:@"@3x"])
            stem = [stem substringToIndex:stem.length - 3];
        if (![stem containsString:@"/"]) [stems addObject:stem];
    };
    take(info[@"CFBundleIconFile"]);
    id files = info[@"CFBundleIconFiles"];
    if ([files isKindOfClass:NSArray.class])
        for (id f in files) take(f);
    for (NSString *key in @[ @"CFBundleIcons", @"CFBundleIcons~ipad" ]) {
        id icons = info[key];
        id primary = [icons isKindOfClass:NSDictionary.class] ? icons[@"CFBundlePrimaryIcon"] : nil;
        files = [primary isKindOfClass:NSDictionary.class] ? primary[@"CFBundleIconFiles"] : nil;
        if ([files isKindOfClass:NSArray.class])
            for (id f in files) take(f);
    }
    // What a bundle that names none is asked for.
    if (!stems.count)
        for (NSString *name in @[ @"Icon", @"Icon-72", @"Icon-Small", @"Icon-Small-50" ]) take(name);
    return stems.array;
}

static BOOL isIcon(NSString *file, NSArray<NSString *> *stems) {
    if ([file.pathExtension caseInsensitiveCompare:@"png"] != NSOrderedSame) return NO;
    NSString *name = file.stringByDeletingPathExtension;
    for (NSString *stem in stems) {
        if (![name hasPrefix:stem]) continue;
        NSString *rest = [name substringFromIndex:stem.length];
        for (NSString *tail in @[ @"", @"@2x", @"@3x", @"~ipad", @"@2x~ipad", @"~iphone",
                                  @"@2x~iphone", @"@3x~iphone" ]) {
            if ([rest isEqualToString:tail]) return YES;
        }
    }
    return NO;
}

// Whose the bundle is, what is put into it is too: a device's installer takes
// an app away again as itself, and a package is installed as root.
static void giveToTheBundles(NSString *path) {
    struct stat bundle;
    if (stat(path.stringByDeletingLastPathComponent.fileSystemRepresentation, &bundle) == 0)
        (void)lchown(path.fileSystemRepresentation, bundle.st_uid, bundle.st_gid);
}

// Puts a property list where the system reads it, unless it is what is there.
static BOOL put(NSDictionary *list, NSString *path, NSError **error) {
    if ([list isEqual:[NSDictionary dictionaryWithContentsOfFile:path]]) return YES;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *directory = path.stringByDeletingLastPathComponent;
    if (![fm fileExistsAtPath:directory]) {
        if (![fm createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:error])
            return NO;
        giveToTheBundles(directory);
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:list
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:error];
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:error]) return NO;
    giveToTheBundles(path);
    return YES;
}

// The language an .lproj is of. Until iOS 4 one was called Japanese as often as
// ja, and the system reads one of the two where a bundle has both.
static NSString *languageOf(NSString *directory) {
    NSString *name = directory.stringByDeletingPathExtension;
    const BOOL word = name.length > 4 && ![name containsString:@"-"] && ![name containsString:@"_"];
    return word ? [NSLocale canonicalLanguageIdentifierFromString:name] : name;
}

// The app's words for the system in each language it has them in -- its name,
// and what it asks for -- and the add-on's in the two it has, for what the app
// says nothing of in any.
static BOOL writeNames(NSString *app, NSString *out, NSError **error) {
    NSDictionary *info = infoOf(app);
    NSMutableDictionary<NSString *, NSMutableDictionary *> *languages =
        [@{@"en" : [NSMutableDictionary dictionary], @"ja" : [NSMutableDictionary dictionary]} mutableCopy];
    // The longer name first, for the shorter to have the last word.
    NSArray *all = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:app error:nil]
        sortedArrayUsingComparator:^(NSString *one, NSString *other) {
            return [@(other.length) compare:@(one.length)];
        }];
    for (NSString *directory in all) {
        if (![directory.pathExtension isEqualToString:@"lproj"]) continue;
        NSString *strings = [[app stringByAppendingPathComponent:directory]
            stringByAppendingPathComponent:@"InfoPlist.strings"];
        NSDictionary *words = [NSDictionary dictionaryWithContentsOfFile:strings];
        if (!words) continue;
        NSString *language = languageOf(directory);
        if (!languages[language]) languages[language] = [NSMutableDictionary dictionary];
        [languages[language] addEntriesFromDictionary:words];
    }
    for (NSString *language in languages) {
        NSMutableDictionary *words = languages[language];
        for (size_t i = 0; i < kPurposeCount; ++i) {
            const struct Purpose *purpose = &kPurposes[i];
            NSString *ours = [language isEqualToString:@"ja"]   ? purpose->japanese
                             : [language isEqualToString:@"en"] ? purpose->english
                                                                : nil;
            words[purpose->key] = appsWords(words, purpose) ?: appsWords(info, purpose) ?: ours;
        }
        NSString *leaf = [NSString stringWithFormat:@"%@.lproj/InfoPlist.strings", language];
        if (!put(words, [out stringByAppendingPathComponent:leaf], error)) return NO;
    }
    return YES;
}

// The program the system starts, signed for the app and for where it is. Made
// beside the one that is there and put in its place whole, and only when it is
// another.
static BOOL writeProgram(NSString *app, NSString *host, NSString *program, NSError **error) {
    NSDictionary *info = infoOf(app);
    NSString *identifier = info[@"CFBundleIdentifier"];
    NSString *where = realPath(app).stringByDeletingLastPathComponent;
    NSArray *groups =
        StandaloneKeychainGroups([app stringByAppendingPathComponent:info[@"CFBundleExecutable"]]);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *made = [program stringByAppendingString:@".new"];
    [fm removeItemAtPath:made error:nil];
    BOOL ok = [fm copyItemAtPath:[host stringByAppendingPathComponent:kStart] toPath:made error:error] &&
              StandaloneSign(made, identifier, StandaloneEntitlements(identifier, where, groups), error);
    if (ok && ![fm contentsEqualAtPath:made andPath:program]) {
        giveToTheBundles(made);
        ok = rename(made.fileSystemRepresentation, program.fileSystemRepresentation) == 0;
        if (!ok && error) *error = said(StandaloneErrorFiles, @(strerror(errno)));
    }
    [fm removeItemAtPath:made error:nil];
    return ok;
}

// What a bundle has of the host's: who the app is to the system, in the host's
// Info.plist, where that app is, the words it asks in, and the program that loads
// the host. The host itself is not in it.
static BOOL writeHosts(NSString *app, NSString *host, NSString *out, NSError **error) {
    NSDictionary *hosts = infoOf(host);
    if (!hosts) {
        if (error) *error = said(StandaloneErrorFiles, @"the host has no Info.plist");
        return NO;
    }
    NSMutableDictionary *info = [StandaloneInfo(infoOf(app), hosts) mutableCopy];
    info[kApp] = realPath(app);
    return put(info, [out stringByAppendingPathComponent:@"Info.plist"], error) &&
           writeNames(app, out, error) &&
           writeProgram(app, host, [out stringByAppendingPathComponent:hosts[@"CFBundleExecutable"]],
                        error);
}

// What the system looks for in the bundle it knows, and is the app's.
static BOOL copyApps(NSString *app, NSString *out, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *stems = iconStems(infoOf(app));
    for (NSString *file in [fm contentsOfDirectoryAtPath:app error:nil]) {
        // Its icons, and its page in the Settings app. What is chosen there is
        // in the app's own preferences.
        if (!isIcon(file, stems) && ![file isEqualToString:@"Settings.bundle"]) continue;
        NSString *from = [app stringByAppendingPathComponent:file];
        NSString *to = [out stringByAppendingPathComponent:file];
        if ([fm contentsEqualAtPath:from andPath:to]) continue;
        [fm removeItemAtPath:to error:nil];
        if (![fm copyItemAtPath:from toPath:to error:error]) return NO;
    }
    return YES;
}

NSString *StandaloneIn(NSString *directory, NSString *app) {
    NSString *identifier = infoOf(app)[@"CFBundleIdentifier"];
    // It is what a package says of itself, and is not to say another place.
    if (![identifier isKindOfClass:NSString.class] || !identifier.length ||
        [identifier hasPrefix:@"."] || [identifier containsString:@"/"])
        return nil;
    return [[directory stringByAppendingPathComponent:identifier]
        stringByAppendingPathComponent:app.lastPathComponent];
}

NSString *StandaloneGuest(NSString *bundle) {
    NSString *app = infoOf(bundle)[kApp];
    return [app isKindOfClass:NSString.class] && app.isAbsolutePath ? app : nil;
}

BOOL StandaloneIsOf(NSString *bundle, NSString *app) {
    NSString *guest = StandaloneGuest(bundle);
    return guest && [guest isEqualToString:realPath(app)];
}

BOOL StandaloneMake(NSString *app, NSString *host, NSString *out, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *identifier = infoOf(app)[@"CFBundleIdentifier"];
    if (![identifier isKindOfClass:NSString.class] || !identifier.length) {
        if (error) *error = said(StandaloneErrorNotAnApp, @"it has no Info.plist with an identifier");
        return NO;
    }
    if (!StandaloneIsThirtyTwoBitOnly(app)) {
        if (error)
            *error = said(StandaloneErrorNotThirtyTwoBit, @"its executable is not 32-bit ARM alone");
        return NO;
    }
    NSString *own = out.stringByDeletingLastPathComponent;
    const BOOL had = [fm fileExistsAtPath:out];
    for (NSString *directory in @[ own, out ]) {
        if ([fm fileExistsAtPath:directory]) continue;
        if (![fm createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:error])
            return NO;
        giveToTheBundles(directory);
    }
    if (copyApps(app, out, error) && writeHosts(app, host, out, error)) {
        // An update may have called the app otherwise, and it is one app.
        for (NSString *name in [fm contentsOfDirectoryAtPath:own error:nil])
            if (![name isEqualToString:out.lastPathComponent])
                [fm removeItemAtPath:[own stringByAppendingPathComponent:name] error:nil];
        return YES;
    }
    // One that was there runs as it did. Half of a new one is no bundle.
    if (!had) [fm removeItemAtPath:out error:nil];
    rmdir(own.fileSystemRepresentation);
    return NO;
}

NSUInteger StandaloneSweep(NSString *directory) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSUInteger swept = 0;
    for (NSString *identifier in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        NSString *own = [directory stringByAppendingPathComponent:identifier];
        BOOL gone = NO;
        for (NSString *name in [fm contentsOfDirectoryAtPath:own error:nil]) {
            NSString *app = StandaloneGuest([own stringByAppendingPathComponent:name]);
            // Where the apps are has to be seen, empty or not, for one to be missed there.
            NSString *apps = app.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            gone = app && [fm contentsOfDirectoryAtPath:apps error:nil] && ![fm fileExistsAtPath:app];
        }
        if (gone && [fm removeItemAtPath:own error:nil]) ++swept;
    }
    return swept;
}
