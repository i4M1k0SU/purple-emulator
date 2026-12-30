// Part of core/host/guest_runtime.mm: where converted images are kept -- an app's in images/X_app, the libraries' in images/lib, images/mods/<id> and images/system -- how a kept one is known to still match what it was built from, and how one nothing uses any more is removed.

// What a kept image's file begins with, or NO when there is no image there, or
// one not packed as this host packs them.
BOOL readImageHeader(NSString* path, ios32::PackedImageHeader* out) {
    NSFileHandle* fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    NSData* head = [fh readDataOfLength:sizeof *out];
    [fh closeFile];
    if (head.length < sizeof *out || memcmp(head.bytes, "IOS32PAK", 8) != 0) return NO;
    memcpy(out, head.bytes, sizeof *out);
    return out->version == ios32::kPackedVersion;
}

// Converts `macho` into a packed image at `path`: the build, and the image it
// made compressed on its way to the file. False, with no file there and `err`
// saying why, when it could not be.
bool convertInto(NSString* path, NSData* macho, BlockProgress* progress, std::string* err) {
    const Ios32ImageBuild* built =
        ios32_image_build(static_cast<const uint8_t*>(macho.bytes), macho.length, nullptr,
                          progress ? &BlockProgress::told : nullptr, progress);
    bool ok = built->status == 0;
    if (ok) {
        uint8_t why[1024];
        const size_t said =
            ios32_image_pack(built->bytes.ptr, built->bytes.len, path.UTF8String, why, sizeof why);
        ok = said == 0;
        if (!ok) err->assign(reinterpret_cast<const char*>(why), std::min(said, sizeof why));
        // The build says it only of a file it wrote itself.
        if (ok && progress) progress->update("done", 1.0f);
    } else {
        err->assign(reinterpret_cast<const char*>(built->error.ptr), built->error.len);
    }
    ios32_image_build_free(built);
    if (!ok) unlink(path.UTF8String);
    return ok;
}

// The libraries the app ships outside Frameworks, by their paths in the bundle:
// what it links from beside its executable, and what it opens itself as it runs
// -- a game's modules, an emulator's cores. By what a file is called, which is
// how an app of thousands of files is gone through quickly, and by what is in it:
// an Android library is a .so too.
NSArray<NSString*>* looseLibraries(NSString* bundle_dir) {
    NSMutableArray<NSString*>* found = [NSMutableArray array];
    NSDirectoryEnumerator<NSString*>* in = [NSFileManager.defaultManager enumeratorAtPath:bundle_dir];
    NSSet<NSString*>* others = [NSSet setWithObjects:@"Frameworks", @"PlugIns", @"Watch", nil];
    for (NSString* file in in) {
        if ([others containsObject:file]) {
            [in skipDescendants];
            continue;
        }
        NSString* kind = file.pathExtension.lowercaseString;
        if (![kind isEqualToString:@"dylib"] && ![kind isEqualToString:@"so"]) continue;
        NSFileHandle* fh = [NSFileHandle
            fileHandleForReadingAtPath:[bundle_dir stringByAppendingPathComponent:file]];
        NSData* head = [fh readDataOfLength:16];
        [fh closeFile];
        uint32_t word[4] = {};
        if (head.length < sizeof word) continue;
        memcpy(word, head.bytes, sizeof word);
        // Several architectures' in one file, or a 32-bit ARM one's: a
        // library's (MH_DYLIB) or a loadable bundle's (MH_BUNDLE).
        const bool fat = word[0] == 0xBEBAFECAu;
        const bool thin = word[0] == 0xFEEDFACEu && word[1] == 12 && (word[3] == 6 || word[3] == 8);
        if (fat || thin) [found addObject:file];
    }
    return [found sortedArrayUsingSelector:@selector(compare:)];
}

// Whether a library's image is one this host built: its format and its
// lowering both this host's. The library half of imageIsCurrent, which asks
// the same two questions of an app's image.
//
// Asked rather than taken on trust because the store is shared and long-lived.
// It used to be enough that an entry existed, so a lowering fix reached every
// app's own code and none of the libraries it shipped: an app converted again
// after the fix got its new image beside the same old libswiftCore.
BOOL libraryImageIsCurrent(NSString* path) {
    ios32::PackedImageHeader hdr;
    if (!readImageHeader(path, &hdr)) return NO;
    return hdr.image.version == ios32::kImageVersion &&
           hdr.image.lowering == ios32::kLoweringRevision;
}

// Makes `images` when it is not there, and excludes it from backup.
//
// Whole: the attribute on a directory covers everything inside it, so this one
// call covers lib, mods, system and every X_app, made before or after it. Asked
// each time the catalog is read rather than once, so that an `images` a person
// deleted in the Files app comes back excluded. Every store below is made
// inside it.
NSString* makeImagesRoot() {
    NSString* root = userImagesRoot();
    [NSFileManager.defaultManager createDirectoryAtPath:root
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    excludeFromBackup(root);
    return root;
}

// Where converted libraries are kept, one copy each however many apps use
// them: images/lib. Beside the apps' own image directories rather than inside
// any of them, so an app that is deleted does not take another's libswiftCore
// with it. It cannot be taken for an app's directory: those all end in `_app`.
//
// Only the libraries apps ship, each reached by a link from
// images/X_app/Frameworks or, one outside the bundle's Frameworks, from
// images/X_app/Libraries. That is what lets collectUnusedLibraries tell
// what is still used by reading links alone. A mod's dylib is in
// images/mods/<id> and a library the launcher ships in images/system, where
// what is current is settled when it is loaded; see removeStoredLibrariesExcept.
//
// One flat directory, each entry checked the way an app's image is
// (libraryImageIsCurrent) and rebuilt in place when it is stale.
//
// Where it is and not that it is there: like the three stores below, it is
// made by the first library stored in it (storeLibrary) and removed with its
// last.
NSString* sharedLibraryDirectory() {
    static NSString* dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dir = [[userImagesRoot() stringByAppendingPathComponent:@"lib"] retain];

        // MIGRATION: Documents/lib and lib/vN from earlier hosts; see
        // migrations.mm.
        migrateSharedLibraryStore(NSFileManager.defaultManager, dir);
    });
    return dir;
}

// images/mods/<id>: the images of the dylibs in mods/<id>/dylib. Made by the
// launch that loads them, and nowhere else.
NSString* modLibraryDirectory(NSString* identifier) {
    return [[userImagesRoot() stringByAppendingPathComponent:@"mods"]
        stringByAppendingPathComponent:identifier];
}

#if IOS32_ADDON
// images/tweaks: the images of the jailbreak's tweaks for a standalone app,
// kept as a mod's are. Apart from those, which pruneOrphanImages removes where
// mods/<id>/dylib holds none.
static NSString* tweakLibraryDirectory() {
    return [userImagesRoot() stringByAppendingPathComponent:@"tweaks"];
}
#endif

// images/system: the images of the libraries the launcher ships (see
// kShippedLibraries). Made the first time an app needs one.
NSString* systemLibraryDirectory() {
    return [userImagesRoot() stringByAppendingPathComponent:@"system"];
}

// What a library's image is called in any of the stores: NAME-DIGEST.i32.
//
// NAME is what the library is called, so a listing of the store says what is
// in it. It is the file's name without `.dylib`, or the framework's directory
// name (`X.framework`), the same name the app's link in images/X_app/Frameworks
// has. DIGEST is the first 16 bytes of the SHA-256 of the library's Mach-O, in
// hex, and is what makes the entry this library's: a library that differs by a
// byte gets an entry of its own, and two apps that ship the same libswiftCore
// share one. 128 bits is more than two libraries will ever agree in by
// accident, and the shorter name keeps the listing readable.
//
// Two apps that ship the same bytes under different names get an entry each.
// That is rare, costs one more copy, and is what keeps the name honest.
NSString* storedLibraryName(NSString* name, NSData* bytes) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes, static_cast<CC_LONG>(bytes.length), digest);
    NSMutableString* out = [NSMutableString stringWithFormat:@"%@-", name];
    for (int i = 0; i < 16; ++i) [out appendFormat:@"%02x", digest[i]];
    [out appendString:@".i32"];
    return out;
}

// A file name as the store compares it: precomposed (NFC).
//
// A name the launcher wrote comes back from a listing decomposed, because
// NSFileManager and -fileSystemRepresentation write NFD, while a bundle's own
// name in Documents/apps is whatever the archive or the Files app wrote --
// often precomposed. The file system treats the two as one name; -isEqual:
// does not. A bundle whose name has a voiced kana in it (ば, U+3070) had its
// image directory written as は followed by U+3099 and compared with the
// precomposed name, so the catalog removed it as the image of an app that was
// gone, a moment after the conversion that made it, and the launch that
// followed found no image. Every set of names here is built and asked through
// this.
static NSString* comparableName(NSString* name) {
    return name.precomposedStringWithCanonicalMapping;
}

// The NAME of a store entry called NAME-DIGEST.i32 (or a part file of one), or
// nil for anything else.
static NSString* storedLibraryStem(NSString* entry) {
    if ([entry hasSuffix:@".part"]) entry = entry.stringByDeletingPathExtension;
    if (![entry.pathExtension isEqualToString:@"i32"]) return nil;
    NSString* base = entry.stringByDeletingPathExtension;
    const NSRange dash = [base rangeOfString:@"-" options:NSBackwardsSearch];
    if (dash.location == NSNotFound || base.length - dash.location - 1 != 32) return nil;
    NSString* digest = [base substringFromIndex:dash.location + 1];
    NSCharacterSet* hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    if ([digest rangeOfCharacterFromSet:hex.invertedSet].location != NSNotFound) return nil;
    return [base substringToIndex:dash.location];
}

// Builds the image of the library `bytes` at `path` unless one current there
// already is (libraryImageIsCurrent). Written to a part file and renamed into
// place, so an entry is never half written: two builds of the same library
// at once each finish their own part file and one wins the rename. The store
// itself is made here, when there is something to keep in it.
bool storeLibrary(NSString* path, NSData* bytes, BlockProgress* progress,
                  std::string* err) {
    if (libraryImageIsCurrent(path)) return true;
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSString* part = [path stringByAppendingPathExtension:@"part"];
    if (!convertInto(part, bytes, progress, err)) return false;
    if (rename(part.UTF8String, path.UTF8String) != 0) {
        *err = std::string("could not be put in place: ") + strerror(errno);
        unlink(part.UTF8String);
        return false;
    }
    return true;
}

// The image of the library `bytes`, called `name`, from the store `dir`,
// built there first if it is missing or stale. `stored` gets the entry's name
// whether or not it opened. Null, with `err` saying why, if it could not be
// had.
Image* openStoredLibrary(NSString* dir, NSString* name, NSData* bytes, NSString** stored,
                         std::string* err) {
    NSString* entry = storedLibraryName(name, bytes);
    if (stored) *stored = entry;
    NSString* path = [dir stringByAppendingPathComponent:entry];
    if (!storeLibrary(path, bytes, nullptr, err)) return nullptr;
    auto* lib = new Image();
    if (!lib->open(path.UTF8String, err)) {
        *err = "did not open: " + *err;
        delete lib;
        return nullptr;
    }
    return lib;
}

// Removes from the store `dir` the entries not in `keep`: with `name`, only
// that library's (NAME-DIGEST.i32 of that NAME), and otherwise all of them.
// A store left with nothing is removed, and images/mods with it when that was
// its last.
//
// This is how images/mods/<id> and images/system lose what is no longer used,
// at the moment it is known: the launch has just hashed every dylib it loads,
// so whatever it did not ask for is a dylib that was taken out or changed, or
// a library the launcher no longer ships the same.
void removeStoredLibrariesExcept(NSString* dir, NSSet<NSString*>* keep, NSString* name) {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSArray<NSString*>* entries = [fm contentsOfDirectoryAtPath:dir error:nil];
    NSUInteger left = entries.count;
    NSMutableSet<NSString*>* kept = [NSMutableSet setWithCapacity:keep.count];
    for (NSString* k in keep) [kept addObject:comparableName(k)];
    for (NSString* entry in entries) {
        if ([kept containsObject:comparableName(entry)]) continue;
        NSString* stem = storedLibraryStem(entry);
        if (!stem || (name && ![comparableName(stem) isEqualToString:comparableName(name)]))
            continue;
        if (unlink([dir stringByAppendingPathComponent:entry].fileSystemRepresentation) == 0) {
            --left;
            logf("ios32: removed %s/%s, which nothing loads now",
                 dir.lastPathComponent.UTF8String, entry.UTF8String);
        }
    }
    if (entries && !left) {
        rmdir(dir.fileSystemRepresentation);
        rmdir([userImagesRoot() stringByAppendingPathComponent:@"mods"].fileSystemRepresentation);
    }
}

// Removes from images/lib every entry that no app's images/X_app/Frameworks
// links to, and images/lib with the last of them.
//
// What is used is read from the links alone, which is a directory listing and
// a readlink per library: milliseconds for a phone full of apps. It is asked
// only when a link may have gone, because nothing else can make an entry
// unused -- after a conversion, which makes an app's links afresh; after an
// app is removed; and after pruneOrphanImages removes a directory whose app is
// gone. Not while a conversion is under way: it writes its entries before it
// links them, and one of them would look unused in between. The conversion
// collects for itself when it is done.
//
// Part files go too: one is only ever there while its conversion runs, and
// none runs while this does.
void collectUnusedLibraries() {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* root = userImagesRoot();
    NSString* lib = sharedLibraryDirectory();
    NSArray<NSString*>* apps = [fm contentsOfDirectoryAtPath:root error:nil];
    // A root that cannot be listed says nothing about what is used.
    if (!apps) return;
    NSMutableSet<NSString*>* used = [NSMutableSet set];
    for (NSString* app in apps) {
        if (![app hasSuffix:@"_app"]) continue;
        for (NSString* kind in @[ @"Frameworks", @"Libraries" ]) {
            NSString* links = [[root stringByAppendingPathComponent:app]
                stringByAppendingPathComponent:kind];
            for (NSString* f in [fm subpathsOfDirectoryAtPath:links error:nil]) {
                NSString* target =
                    [fm destinationOfSymbolicLinkAtPath:[links stringByAppendingPathComponent:f] error:nil];
                if (target) [used addObject:comparableName(target.lastPathComponent)];
            }
        }
    }
    NSUInteger removed = 0;
    unsigned long long bytes = 0;
    for (NSString* entry in [fm contentsOfDirectoryAtPath:lib error:nil]) {
        if (![entry hasSuffix:@".i32"] && ![entry hasSuffix:@".i32.part"]) continue;
        if ([used containsObject:comparableName(entry)]) continue;
        NSString* path = [lib stringByAppendingPathComponent:entry];
        const unsigned long long size = [fm attributesOfItemAtPath:path error:nil].fileSize;
        if (unlink(path.fileSystemRepresentation) == 0) {
            ++removed;
            bytes += size;
        }
    }
    // Which does nothing while there is anything in it.
    rmdir(lib.fileSystemRepresentation);
    if (removed) {
        logf("ios32: removed %lu library image(s) no app links (%llu MB)",
             (unsigned long)removed, bytes >> 20);
    }
}

// SHA-256 of `bytes`, in hex.
static NSString* sha256Hex(NSData* bytes) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes, static_cast<CC_LONG>(bytes.length), digest);
    NSMutableString* hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
    for (unsigned char b : digest) [hex appendFormat:@"%02x", b];
    return hex;
}

// What an app's image was built from, kept beside it as images/X_app/source.plist:
// the executable's name, size, modification time, and the SHA-256 of its bytes.
//
// The image is outside the bundle now, so replacing the bundle no longer takes
// the image with it, and something has to say that the image belongs to the
// bundle that is there. The digest is what says it, the way the digest in a
// library's name in images/lib does. Hashing every executable each time the
// catalog is read would cost a second or more on a phone with a few large
// apps, so the size and time stand in for it until one of them moves: only
// then is the executable hashed, and an executable with the same bytes keeps
// its image. That is the usual case when an .ipa of the same app is added
// again -- the extraction gives every file a new time.
static NSString* imageSourcePath(NSString* bundle_dir) {
    return [imageDirectoryFor(bundle_dir) stringByAppendingPathComponent:@"source.plist"];
}

// Records `exe` as what the image for `bundle_dir` was built from. `sha256`
// may be nil, when nobody has hashed it; see imageMatchesBundle.
void recordImageSource(NSString* bundle_dir, NSString* exe, NSString* sha256) {
    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:exe error:nil];
    if (!attrs) return;
    NSMutableDictionary* stamp = [NSMutableDictionary dictionary];
    stamp[@"executable"] = exe.lastPathComponent;
    stamp[@"size"] = @(attrs.fileSize);
    stamp[@"modified"] = @(attrs.fileModificationDate.timeIntervalSinceReferenceDate);
    if (sha256) stamp[@"sha256"] = sha256;
    [stamp writeToFile:imageSourcePath(bundle_dir) atomically:YES];
}

// Whether the image for `bundle_dir` was built from the executable there now.
//
// An image with no record is one a tool put in place -- tools/compat/crawl.py
// stages its cached images that way -- or one moveImagesOutOfBundles moved out
// of the bundle an earlier host built it in. It is taken as the bundle's and
// recorded without a digest when its header is of the executable there: the
// slice the converter would pick, its entry point and the span of its
// segments (ios32_image_header_is_of). One that is not is another executable's
// and is converted again. It used to be taken on trust, and a crawl that
// matched its cached images by the bundle's name alone ran two versions of a
// game on the image of a third edition that shares the name. Without a
// digest, a later change of size or time cannot be settled by hashing, and
// the app is converted again.
BOOL imageMatchesBundle(NSString* bundle_dir, NSString* exe) {
    // No executable to compare is not a reason to throw the image away; the
    // launch says what is wrong with the bundle.
    NSDictionary* attrs = exe ? [NSFileManager.defaultManager attributesOfItemAtPath:exe
                                                                               error:nil]
                              : nil;
    if (!attrs) return YES;
    NSDictionary* stamp = [NSDictionary dictionaryWithContentsOfFile:imageSourcePath(bundle_dir)];
    if (!stamp) {
        ios32::PackedImageHeader packed;
        NSData* mach = [NSData dataWithContentsOfFile:exe
                                              options:NSDataReadingMappedIfSafe
                                                error:nil];
        const BOOL read = readImageHeader(imagePathFor(bundle_dir), &packed);
        const ios32::ImageHeader& hdr = packed.image;
        if (mach.length && read &&
            !ios32_image_header_is_of(hdr.cpu_subtype, hdr.entry, hdr.vm_base, hdr.vm_size,
                                      (const uint8_t*)mach.bytes, (size_t)mach.length)) {
            logf("ios32: %s's image has no record of its source and is not of the "
                 "executable there (it says subtype %u, entry %#x, %#x bytes at %#x); "
                 "converting it again",
                 bundle_dir.lastPathComponent.UTF8String, hdr.cpu_subtype, hdr.entry,
                 hdr.vm_size, hdr.vm_base);
            return NO;
        }
        recordImageSource(bundle_dir, exe, nil);
        return YES;
    }
    const BOOL same_name = [stamp[@"executable"] isEqual:exe.lastPathComponent];
    const BOOL same_size = [stamp[@"size"] isEqual:@(attrs.fileSize)];
    const double then = [stamp[@"modified"] doubleValue];
    const double now = attrs.fileModificationDate.timeIntervalSinceReferenceDate;
    // A second of slack, for the reason sameFile gives.
    if (same_name && same_size && fabs(now - then) < 1.0) return YES;
    NSString* want = stamp[@"sha256"];
    if (![want isKindOfClass:NSString.class]) {
        logf("ios32: %s changed and its image has no digest to compare; converting it "
             "again",
             bundle_dir.lastPathComponent.UTF8String);
        return NO;
    }
    NSData* bytes = [NSData dataWithContentsOfFile:exe
                                           options:NSDataReadingMappedIfSafe
                                             error:nil];
    if (!bytes) return YES;
    NSString* have = sha256Hex(bytes);
    if ([have isEqualToString:want]) {
        recordImageSource(bundle_dir, exe, have);
        return YES;
    }
    logf("ios32: %s has a different executable from the one its image was built "
         "from; converting it again",
         bundle_dir.lastPathComponent.UTF8String);
    return NO;
}

// Whether every library image the app's conversion linked is current. A
// dangling link is not.
//
// Nor is an image that never had its libraries converted: no
// images/X_app/Frameworks at all, beside a bundle that ships a library. The
// conversion makes that directory before it converts the first library, so
// its absence says the image came from somewhere else -- tools/compat/crawl.py
// stages its cached guest.i32 alone -- and a Swift app run from such an image
// met every symbol of its runtime as an unimplemented import. A library that
// failed to convert leaves the directory there without its link, and is not
// asked for again. The same of images/X_app/Libraries and the libraries the
// bundle has elsewhere.
BOOL librariesAreCurrent(NSString* bundle_dir) {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* fw = [imageDirectoryFor(bundle_dir) stringByAppendingPathComponent:@"Frameworks"];
    NSArray<NSString*>* links = [fm contentsOfDirectoryAtPath:fw error:nil];
    if (!links) {
        NSString* shipped = [bundle_dir stringByAppendingPathComponent:@"Frameworks"];
        for (NSString* f in [fm contentsOfDirectoryAtPath:shipped error:nil]) {
            if ([f.pathExtension isEqualToString:@"dylib"] ||
                [f.pathExtension isEqualToString:@"framework"]) {
                logf("ios32: %s ships %s and its image has no libraries; converting it "
                     "again",
                     bundle_dir.lastPathComponent.UTF8String, f.UTF8String);
                return NO;
            }
        }
    }
    NSString* loose = [imageDirectoryFor(bundle_dir) stringByAppendingPathComponent:@"Libraries"];
    NSArray<NSString*>* loose_links = [fm subpathsOfDirectoryAtPath:loose error:nil];
    if (!loose_links) {
        if (NSString* first = looseLibraries(bundle_dir).firstObject) {
            logf("ios32: %s ships %s and its image has no libraries; converting it again",
                 bundle_dir.lastPathComponent.UTF8String, first.UTF8String);
            return NO;
        }
        // It has none, which took a walk through the whole bundle to learn.
        // The empty directory a conversion leaves says so to the next reading.
        [fm createDirectoryAtPath:loose withIntermediateDirectories:NO attributes:nil error:nil];
    }
    for (NSArray<NSString*>* of in @[ links ?: @[], loose_links ?: @[] ]) {
        for (NSString* f in of) {
            if (![f.pathExtension isEqualToString:@"i32"]) continue;
            if (!libraryImageIsCurrent([of == links ? fw : loose stringByAppendingPathComponent:f])) {
                logf("ios32: %s's image of %s is missing or stale; converting it again",
                     bundle_dir.lastPathComponent.UTF8String, f.UTF8String);
                return NO;
            }
        }
    }
    return YES;
}

// Removes the image directories whose bundle is gone, and the mod images of
// an identifier whose mods/<id>/dylib holds no dylib. `bundle_names` is the
// listing of Documents/apps the catalog was just built from; nil, when that
// listing could not be read, removes nothing. Says how many app directories
// went, since only those can leave a library unused.
//
// A bundle deleted from the launcher takes its images with it (removeApp), but
// one deleted or renamed in the Files app does not, and an image is the
// largest thing this app keeps. A mod's dylib that is changed is noticed by
// the next launch of its app; one whose directory is deleted, with an app that
// is never launched again, is noticed only here.
NSUInteger pruneOrphanImages(NSFileManager* fm, NSArray<NSString*>* bundle_names) {
    if (!bundle_names) return 0;
    NSMutableSet<NSString*>* wanted = [NSMutableSet set];
    for (NSString* name in bundle_names) {
        if ([name.pathExtension isEqualToString:@"app"])
            [wanted addObject:comparableName(imageDirectoryName(name))];
    }
    NSString* root = userImagesRoot();
    NSUInteger removed = 0;
    for (NSString* entry in [fm contentsOfDirectoryAtPath:root error:nil]) {
        if (![entry hasSuffix:@"_app"] || [wanted containsObject:comparableName(entry)]) continue;
        if ([fm removeItemAtPath:[root stringByAppendingPathComponent:entry] error:nil]) {
            ++removed;
            logf("ios32: removed images/%s, whose app is gone", entry.UTF8String);
        }
    }
    NSString* mods = [root stringByAppendingPathComponent:@"mods"];
    for (NSString* ident in [fm contentsOfDirectoryAtPath:mods error:nil]) {
        BOOL has_dylib = NO;
        for (NSString* f in [fm contentsOfDirectoryAtPath:userModsDylibDirectory(ident) error:nil])
            has_dylib = has_dylib || [f.pathExtension isEqualToString:@"dylib"];
        if (has_dylib) continue;
        if ([fm removeItemAtPath:[mods stringByAppendingPathComponent:ident] error:nil])
            logf("ios32: removed images/mods/%s, whose dylibs are gone", ident.UTF8String);
    }
    rmdir(mods.fileSystemRepresentation);
    return removed;
}

// Removes the bundle overlays of apps that are gone: every one under
// Library/overlays whose name is no identifier in `identifiers`, the apps the
// catalog has just listed. nil, when that listing could not be read, removes
// nothing.
//
// Beside pruneOrphanImages and for its reason: removeApp takes an app's
// overlay with it, but a bundle deleted in the Files app leaves it. Its files
// are second names of the bundle's own, so while it stands the deletion has
// given back none of the app's bytes, and the next launch, which would remove
// it, never comes. `running` is the identifier of the app that is up, whose
// overlay is the bundle it is reading, whatever became of the other.
void pruneOrphanOverlays(NSFileManager* fm, NSSet<NSString*>* identifiers, NSString* running) {
    if (!identifiers) return;
    NSMutableSet<NSString*>* wanted = [NSMutableSet set];
    for (NSString* ident in identifiers) [wanted addObject:comparableName(ident)];
    if (running) [wanted addObject:comparableName(running)];
    NSString* root = bundleOverlaysRoot();
    for (NSString* entry in [fm contentsOfDirectoryAtPath:root error:nil]) {
        if ([wanted containsObject:comparableName(entry)]) continue;
        if ([fm removeItemAtPath:[root stringByAppendingPathComponent:entry] error:nil])
            logf("ios32: removed the bundle overlay of %s, whose app is gone", entry.UTF8String);
    }
}
