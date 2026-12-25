#import "standalone.h"

#import "sign.h"
#import "slices.h"

#include <sys/stat.h>
#include <unistd.h>

static NSString *const kDomain = @"PurpleStandalone";
// The program in the host's bundle that a standalone app is given for its own.
static NSString *const kStart = @"standalone-start";

static NSError *said(StandaloneError code, NSString *words) {
    return [NSError errorWithDomain:kDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey : words}];
}

static NSDictionary *infoOf(NSString *bundle) {
    return [NSDictionary
        dictionaryWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Info.plist"]];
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
        @"LSSupportsOpeningDocumentsInPlace", @"NSHumanReadableCopyright",
    ];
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
    // The app's own words for what it asks permission for, where it has any.
    // The host's stay for the rest: an app older than a purpose string has
    // none, and iOS ends a process that asks without one.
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

// The host's words for the system out of the strings of its bundle, less its
// own name, and the app's put in: one language at a time, whichever has it.
static BOOL writeNames(NSString *app, NSString *host, NSString *out, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *ofIdentity = @[ @"CFBundleName", @"CFBundleDisplayName" ];
    NSMutableSet<NSString *> *languages = [NSMutableSet set];
    for (NSString *root in @[ app, host ]) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil])
            if ([name.pathExtension isEqualToString:@"lproj"]) [languages addObject:name];
    }
    for (NSString *language in languages) {
        NSString *leaf = [language stringByAppendingPathComponent:@"InfoPlist.strings"];
        NSDictionary *hosts =
            [NSDictionary dictionaryWithContentsOfFile:[host stringByAppendingPathComponent:leaf]];
        NSDictionary *apps =
            [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:leaf]];
        if (!hosts && !apps) continue;
        NSMutableDictionary *names = [NSMutableDictionary dictionaryWithDictionary:hosts ?: @{}];
        [names removeObjectsForKeys:ofIdentity];
        [names addEntriesFromDictionary:apps ?: @{}];
        if (!put(names, [out stringByAppendingPathComponent:leaf], error)) return NO;
    }
    return YES;
}

// The program the system starts, signed for the app. Made beside the one that
// is there and put in its place whole, and only when it is another.
static BOOL writeProgram(NSString *identifier, NSString *host, NSString *program, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *made = [program stringByAppendingString:@".new"];
    [fm removeItemAtPath:made error:nil];
    BOOL ok = [fm copyItemAtPath:[host stringByAppendingPathComponent:kStart] toPath:made error:error] &&
              StandaloneSign(made, identifier, StandaloneEntitlements(identifier), error);
    if (ok && ![fm contentsEqualAtPath:made andPath:program]) {
        giveToTheBundles(made);
        ok = rename(made.fileSystemRepresentation, program.fileSystemRepresentation) == 0;
        if (!ok && error) *error = said(StandaloneErrorFiles, @(strerror(errno)));
    }
    [fm removeItemAtPath:made error:nil];
    return ok;
}

// What a bundle has of the host's: who the app is to the system, in the host's
// Info.plist, the words it asks in, and the program that loads the host. The
// host itself is not in it.
static BOOL writeHosts(NSString *app, NSString *host, NSString *out, NSError **error) {
    NSDictionary *info = infoOf(app), *hosts = infoOf(host);
    if (!hosts) {
        if (error) *error = said(StandaloneErrorFiles, @"the host has no Info.plist");
        return NO;
    }
    return put(StandaloneInfo(info, hosts), [out stringByAppendingPathComponent:@"Info.plist"], error) &&
           writeNames(app, host, out, error) &&
           writeProgram(info[@"CFBundleIdentifier"], host,
                        [out stringByAppendingPathComponent:hosts[@"CFBundleExecutable"]], error);
}

// What the system looks for in the bundle it knows, and is the app's.
static BOOL copyApps(NSString *app, NSString *out, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *stems = iconStems(infoOf(app));
    for (NSString *file in [fm contentsOfDirectoryAtPath:app error:nil]) {
        // Its icons, and its page in the Settings app. What is chosen there is
        // in the app's own preferences.
        if (!isIcon(file, stems) && ![file isEqualToString:@"Settings.bundle"]) continue;
        if (![fm copyItemAtPath:[app stringByAppendingPathComponent:file]
                         toPath:[out stringByAppendingPathComponent:file]
                          error:error])
            return NO;
    }
    return YES;
}

BOOL StandaloneMake(NSString *app, NSString *host, NSString *out, BOOL move, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *info = infoOf(app);
    NSString *identifier = info[@"CFBundleIdentifier"];
    if (![identifier isKindOfClass:NSString.class] || !identifier.length) {
        if (error) *error = said(StandaloneErrorNotAnApp, @"it has no Info.plist with an identifier");
        return NO;
    }
    if ([fm fileExistsAtPath:[app stringByAppendingPathComponent:@"Guest"]] &&
        [info[@"CFBundleExecutable"] isEqual:infoOf(host)[@"CFBundleExecutable"]]) {
        if (error) *error = said(StandaloneErrorAlready, @"it carries an app already");
        return NO;
    }
    if (!StandaloneIsThirtyTwoBitOnly(app)) {
        if (error)
            *error = said(StandaloneErrorNotThirtyTwoBit, @"its executable is not 32-bit ARM alone");
        return NO;
    }
    if (![fm createDirectoryAtPath:out withIntermediateDirectories:NO attributes:nil error:error]) return NO;
    NSString *guest = [out stringByAppendingPathComponent:@"Guest"];
    NSString *inside = [guest stringByAppendingPathComponent:app.lastPathComponent];
    // The app last, so that everything that can fail has not by the time it
    // is moved, and a rename either happens or does not.
    if (copyApps(app, out, error) && writeHosts(app, host, out, error) &&
        [fm createDirectoryAtPath:guest withIntermediateDirectories:NO attributes:nil error:error] &&
        (move ? [fm moveItemAtPath:app toPath:inside error:error]
              : [fm copyItemAtPath:app toPath:inside error:error])) {
        return YES;
    }
    [fm removeItemAtPath:out error:nil];
    return NO;
}

BOOL StandaloneWrap(NSString *app, NSString *host, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    // Beside the app, so that each move is a rename: under a name the caller,
    // who may be about to list the directory, does not take for an app's.
    NSString *aside = [app.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:[@".standalone-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *made = [aside stringByAppendingPathComponent:app.lastPathComponent];
    if (![fm createDirectoryAtPath:aside withIntermediateDirectories:NO attributes:nil error:error])
        return NO;
    BOOL ok = StandaloneMake(app, host, made, YES, error);
    if (ok && ![fm moveItemAtPath:made toPath:app error:error]) {
        ok = NO;
        // It is in there by now, and what is there is about to go.
        if (![fm moveItemAtPath:StandaloneGuest(made) toPath:app error:nil]) return NO;
    }
    [fm removeItemAtPath:aside error:nil];
    return ok;
}

BOOL StandaloneRefresh(NSString *bundle, NSString *host, NSError **error) {
    NSString *app = StandaloneGuest(bundle);
    if (!app || ![infoOf(bundle)[@"CFBundleExecutable"] isEqual:infoOf(host)[@"CFBundleExecutable"]]) {
        if (error) *error = said(StandaloneErrorNotAnApp, @"it is not a standalone app");
        return NO;
    }
    return writeHosts(app, host, bundle, error);
}

NSString *StandaloneGuest(NSString *bundle) {
    NSString *inside = [bundle stringByAppendingPathComponent:@"Guest"];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:inside error:nil])
        if ([name.pathExtension isEqualToString:@"app"])
            return [inside stringByAppendingPathComponent:name];
    return nil;
}
