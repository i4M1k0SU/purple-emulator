#import "standalone.h"

#import "sign.h"

#import <libkern/OSByteOrder.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>

static NSString *const kDomain = @"PurpleStandalone";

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
    NSFileHandle *file =
        [NSFileHandle fileHandleForReadingAtPath:[app stringByAppendingPathComponent:name]];
    // The headers of every slice are in here: a universal header names twenty
    // bytes a slice, and what is asked is only what it names.
    NSData *head = [file readDataOfLength:4096];
    [file closeFile];
    if (head.length < sizeof(struct mach_header)) return NO;
    const uint32_t magic = *(const uint32_t *)head.bytes;
    if (magic == MH_MAGIC) {
        return ((const struct mach_header *)head.bytes)->cputype == CPU_TYPE_ARM;
    }
    if (OSSwapBigToHostInt32(magic) != FAT_MAGIC) return NO;
    const struct fat_header *fat = head.bytes;
    const struct fat_arch *arch = (const struct fat_arch *)(fat + 1);
    const uint32_t count = OSSwapBigToHostInt32(fat->nfat_arch);
    BOOL arm = NO;
    for (uint32_t i = 0; i < count; ++i) {
        if ((const uint8_t *)(arch + i + 1) > (const uint8_t *)head.bytes + head.length) return NO;
        const cpu_type_t cpu = (cpu_type_t)OSSwapBigToHostInt32((uint32_t)arch[i].cputype);
        if (cpu == CPU_TYPE_ARM64) return NO;
        if (cpu == CPU_TYPE_ARM) arm = YES;
    }
    return arm;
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

// The host's own name out of the strings of its bundle, and the app's names
// put in: one language at a time, whichever of the two has it.
static BOOL writeNames(NSString *app, NSString *out, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *ofIdentity = @[ @"CFBundleName", @"CFBundleDisplayName" ];
    NSMutableSet<NSString *> *languages = [NSMutableSet set];
    for (NSString *root in @[ app, out ]) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil])
            if ([name.pathExtension isEqualToString:@"lproj"]) [languages addObject:name];
    }
    for (NSString *language in languages) {
        NSString *leaf = [language stringByAppendingPathComponent:@"InfoPlist.strings"];
        NSString *to = [out stringByAppendingPathComponent:leaf];
        NSDictionary *hosts = [NSDictionary dictionaryWithContentsOfFile:to];
        NSDictionary *apps =
            [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:leaf]];
        if (!hosts && !apps) continue;
        NSMutableDictionary *names = [NSMutableDictionary dictionaryWithDictionary:hosts ?: @{}];
        [names removeObjectsForKeys:ofIdentity];
        [names addEntriesFromDictionary:apps ?: @{}];
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:names
                                                                  format:NSPropertyListBinaryFormat_v1_0
                                                                 options:0
                                                                   error:error];
        if (!data) return NO;
        if (![fm createDirectoryAtPath:to.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:error] ||
            ![data writeToFile:to options:NSDataWritingAtomic error:error]) {
            return NO;
        }
    }
    return YES;
}

static BOOL fill(NSString *app, NSString *out, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *info = infoOf(app);
    NSDictionary *host = infoOf(out);
    if (!host) {
        if (error) *error = said(StandaloneErrorFiles, @"the host has no Info.plist");
        return NO;
    }
    NSData *data =
        [NSPropertyListSerialization dataWithPropertyList:StandaloneInfo(info, host)
                                                   format:NSPropertyListBinaryFormat_v1_0
                                                  options:0
                                                    error:error];
    if (!data || ![data writeToFile:[out stringByAppendingPathComponent:@"Info.plist"]
                            options:NSDataWritingAtomic
                              error:error]) {
        return NO;
    }
    NSArray *stems = iconStems(info);
    for (NSString *file in [fm contentsOfDirectoryAtPath:app error:nil]) {
        if (!isIcon(file, stems)) continue;
        NSString *to = [out stringByAppendingPathComponent:file];
        [fm removeItemAtPath:to error:nil];
        if (![fm copyItemAtPath:[app stringByAppendingPathComponent:file] toPath:to error:error])
            return NO;
    }
    if (!writeNames(app, out, error)) return NO;
    // The app's page in the Settings app, which looks for it in the bundle it
    // knows. What is chosen there is in the app's own preferences.
    NSString *page = [app stringByAppendingPathComponent:@"Settings.bundle"];
    if ([fm fileExistsAtPath:page] &&
        ![fm copyItemAtPath:page toPath:[out stringByAppendingPathComponent:@"Settings.bundle"] error:error])
        return NO;
    NSString *identifier = info[@"CFBundleIdentifier"];
    if (!StandaloneSign([out stringByAppendingPathComponent:host[@"CFBundleExecutable"]], identifier,
                        StandaloneEntitlements(identifier), error))
        return NO;
    return [fm createDirectoryAtPath:[out stringByAppendingPathComponent:@"Guest"]
         withIntermediateDirectories:NO
                          attributes:nil
                               error:error];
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
    if (![fm copyItemAtPath:host toPath:out error:error]) return NO;
    NSString *inside = [[out stringByAppendingPathComponent:@"Guest"]
        stringByAppendingPathComponent:app.lastPathComponent];
    // The app last, so that everything that can fail has not by the time it
    // is moved, and a rename either happens or does not.
    if (fill(app, out, error) &&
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

NSString *StandaloneGuest(NSString *bundle) {
    NSString *inside = [bundle stringByAppendingPathComponent:@"Guest"];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:inside error:nil])
        if ([name.pathExtension isEqualToString:@"app"])
            return [inside stringByAppendingPathComponent:name];
    return nil;
}
