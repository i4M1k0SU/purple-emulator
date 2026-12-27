// Part of core/host/guest_runtime.mm: moving what earlier hosts left where this one no longer looks.
//
// Every function here is a migration, and each is called from exactly one place
// marked `MIGRATION:`. The host has not been released, so all of them go once
// the devices it ran on have been through them: delete this file, its #include,
// and the marked lines. docs/migrations.md lists each one, its call site and
// what to simplify after it.
//
// A migration that fails says so in the log and leaves the old directory where
// it was, so nothing is lost; the guest then starts with the new, empty one.

// Whether `dir` holds an entry spelt exactly `name`. Read from the listing,
// because the simulator's disk ignores case and -fileExistsAtPath: answers
// for `documents` when only `Documents` is there.
static BOOL hasExactly(NSFileManager* fm, NSString* dir, NSString* name) {
    return [[fm contentsOfDirectoryAtPath:dir error:nil] containsObject:name];
}

// Moves from_dir/from_name to to_dir/to_name when only the first is there.
// rename(2), which also changes only the case of a name on a disk that
// ignores case. When both are there, which only a person making one by hand
// does, the new one is kept and the old one left alone.
static void moveIfOnlyOld(NSFileManager* fm, NSString* from_dir, NSString* from_name,
                          NSString* to_dir, NSString* to_name) {
    if (!hasExactly(fm, from_dir, from_name)) return;
    NSString* from = [from_dir stringByAppendingPathComponent:from_name];
    NSString* to = [to_dir stringByAppendingPathComponent:to_name];
    if (hasExactly(fm, to_dir, to_name)) {
        logf("ios32: migration: both %s and %s are there; %s is left as it is",
             from.UTF8String, to.UTF8String, from.UTF8String);
        return;
    }
    if (rename(from.fileSystemRepresentation, to.fileSystemRepresentation) != 0) {
        logf("ios32: migration: could not move %s to %s (%s)", from.UTF8String,
             to.UTF8String, strerror(errno));
        return;
    }
    logf("ios32: migration: moved %s to %s", from.UTF8String, to.UTF8String);
}

// A guest's own directories as earlier hosts spelled and placed them.
//
// - data/<id>/documents and data/<id>/library became Documents and Library,
//   the way a phone spells them.
// - data/<id>/Library/Keychain became data/<id>/Keychain, outside the guest's
//   home, as a phone keeps a keychain outside the container.
// - mods/<id>/documents and mods/<id>/library became Documents and Library,
//   to match data.
//
// Called once per launch, before setGuestContainer links the guest's home to
// these directories and before applyWritableMods reads the mods.
void migrateGuestDirectories(NSString* identifier) {
    // A standalone app's container was never laid out by an earlier host.
    if (!identifier.length || standaloneAppsRoot()) return;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                              NSUserDomainMask, YES)[0];
    NSString* data = [[documents stringByAppendingPathComponent:@"data"]
        stringByAppendingPathComponent:identifier];
    NSString* mods = [userModsRoot() stringByAppendingPathComponent:identifier];
    for (NSString* dir in @[ data, mods ]) {
        moveIfOnlyOld(fm, dir, @"documents", dir, @"Documents");
        moveIfOnlyOld(fm, dir, @"library", dir, @"Library");
    }
    moveIfOnlyOld(fm, [data stringByAppendingPathComponent:@"Library"], @"Keychain", data,
                  @"Keychain");
}

// The library store as earlier hosts kept it, moved into images/lib (`dir`).
//
// - Documents/lib/vN/*.i32: the format version was in the path. Newest
//   version first, so its copy of an entry is the one kept.
// - Documents/lib/*.i32: flat, but beside images rather than inside it.
//
// An entry already in images/lib is kept and the old one dropped. An entry
// from an older format is rebuilt the first time an app needs it; see
// libraryImageIsCurrent. Documents/lib is removed afterwards: everything left
// in it is derived (part files, entries already moved).
//
// The links an app's conversion made pointed at ../../../lib/<digest>.i32,
// from images/X_app/Frameworks to Documents/lib. Each is made again pointing
// at ../../lib/<digest>.i32, which is images/lib.
//
// Called once per process, from sharedLibraryDirectory.
void migrateSharedLibraryStore(NSFileManager* fm, NSString* dir) {
    if (standaloneAppsRoot()) return;
    NSString* documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                              NSUserDomainMask, YES)[0];
    NSString* old_root = [documents stringByAppendingPathComponent:@"lib"];
    if ([fm attributesOfItemAtPath:old_root error:nil]) {
        // The flat entries count as the newest: they were written by the host
        // that came after lib/vN.
        NSMutableArray<NSString*>* sources = [NSMutableArray arrayWithObject:old_root];
        NSMutableArray<NSString*>* versions = [NSMutableArray array];
        for (NSString* name in [fm contentsOfDirectoryAtPath:old_root error:nil]) {
            if (name.length < 2 || [name characterAtIndex:0] != 'v') continue;
            NSString* digits = [name substringFromIndex:1];
            if ([digits rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet]
                    .location != NSNotFound) {
                continue;
            }
            [versions addObject:name];
        }
        [versions sortUsingComparator:^NSComparisonResult(NSString* a, NSString* b) {
            return [b compare:a options:NSNumericSearch];
        }];
        for (NSString* version in versions)
            [sources addObject:[old_root stringByAppendingPathComponent:version]];
        NSUInteger moved = 0;
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString* from_dir in sources) {
            for (NSString* f in [fm contentsOfDirectoryAtPath:from_dir error:nil]) {
                if (![f.pathExtension isEqualToString:@"i32"]) continue;
                NSString* to = [dir stringByAppendingPathComponent:f];
                if ([fm attributesOfItemAtPath:to error:nil]) continue;
                if (rename([from_dir stringByAppendingPathComponent:f].fileSystemRepresentation,
                           to.fileSystemRepresentation) == 0) {
                    ++moved;
                }
            }
        }
        [fm removeItemAtPath:old_root error:nil];
        rmdir(dir.fileSystemRepresentation);  // where there was nothing to move
        logf("ios32: migration: moved %lu library image(s) from Documents/lib into "
             "images/lib",
             (unsigned long)moved);
    }

    NSString* images = userImagesRoot();
    NSUInteger relinked = 0;
    for (NSString* app in [fm contentsOfDirectoryAtPath:images error:nil]) {
        if (![app hasSuffix:@"_app"]) continue;
        NSString* fw = [[images stringByAppendingPathComponent:app]
            stringByAppendingPathComponent:@"Frameworks"];
        for (NSString* f in [fm contentsOfDirectoryAtPath:fw error:nil]) {
            NSString* link = [fw stringByAppendingPathComponent:f];
            NSString* target = [fm destinationOfSymbolicLinkAtPath:link error:nil];
            if (![target hasPrefix:@"../../../lib/"]) continue;
            NSString* relative =
                [@"../../lib" stringByAppendingPathComponent:target.lastPathComponent];
            unlink(link.fileSystemRepresentation);
            if (symlink(relative.fileSystemRepresentation, link.fileSystemRepresentation) == 0)
                ++relinked;
        }
    }
    if (relinked) {
        logf("ios32: migration: pointed %lu library link(s) at images/lib",
             (unsigned long)relinked);
    }
}

// The images earlier hosts wrote inside each bundle, moved out to images/X_app.
//
// guest.i32 is moved as it is. The links in X.app/Frameworks pointed at
// ../../../lib/vN/<digest>.i32 (Documents/lib/vN); each is made again in
// images/X_app/Frameworks pointing at ../../lib/<digest>.i32 (images/lib),
// which is where migrateSharedLibraryStore moves the entry. An image that is not a link --
// from before the shared store -- is moved as it is. Anything left in the
// bundle (part files, a second copy) is removed, so the bundle holds only the
// app.
//
// A moved image has no source.plist, and imageMatchesBundle takes such an
// image as the bundle's; see there.
//
// Called from the catalog, before anything is listed. One stat per app when
// there is nothing to move.
void moveImagesOutOfBundles(NSFileManager* fm, NSString* user_root) {
    if (standaloneAppsRoot()) return;
    for (NSString* name in [fm contentsOfDirectoryAtPath:user_root error:nil]) {
        if (![name.pathExtension isEqualToString:@"app"]) continue;
        NSString* dir = [user_root stringByAppendingPathComponent:name];
        NSString* old = [dir stringByAppendingPathComponent:@"guest.i32"];
        NSString* old_part = [old stringByAppendingPathExtension:@"part"];
        NSString* fw = [dir stringByAppendingPathComponent:@"Frameworks"];
        NSMutableArray<NSString*>* fw_images = [NSMutableArray array];
        for (NSString* f in [fm contentsOfDirectoryAtPath:fw error:nil]) {
            if ([f hasSuffix:@".i32"] || [f hasSuffix:@".i32.part"]) [fw_images addObject:f];
        }
        const BOOL had = [fm attributesOfItemAtPath:old error:nil] != nil;
        const BOOL had_part = [fm attributesOfItemAtPath:old_part error:nil] != nil;
        if (!had && !had_part && !fw_images.count) continue;

        NSString* into = imageDirectoryFor(dir);
        NSString* into_fw = [into stringByAppendingPathComponent:@"Frameworks"];
        [fm createDirectoryAtPath:into withIntermediateDirectories:YES attributes:nil error:nil];
        NSString* to = [into stringByAppendingPathComponent:@"guest.i32"];
        if (had && ![fm attributesOfItemAtPath:to error:nil]) {
            rename(old.fileSystemRepresentation, to.fileSystemRepresentation);
        }
        unlink(old.fileSystemRepresentation);
        unlink(old_part.fileSystemRepresentation);
        for (NSString* f in fw_images) {
            NSString* from = [fw stringByAppendingPathComponent:f];
            NSString* dest = [into_fw stringByAppendingPathComponent:f];
            if ([f hasSuffix:@".i32"] && ![fm attributesOfItemAtPath:dest error:nil]) {
                [fm createDirectoryAtPath:into_fw
                    withIntermediateDirectories:YES
                                     attributes:nil
                                          error:nil];
                NSString* target = [fm destinationOfSymbolicLinkAtPath:from error:nil];
                if (target) {
                    NSString* relative = [@"../../lib"
                        stringByAppendingPathComponent:target.lastPathComponent];
                    symlink(relative.fileSystemRepresentation, dest.fileSystemRepresentation);
                } else {
                    rename(from.fileSystemRepresentation, dest.fileSystemRepresentation);
                }
            }
            unlink(from.fileSystemRepresentation);
        }
        logf("ios32: migration: moved %s's image out of the bundle into images/%s",
             name.UTF8String, imageDirectoryName(name).UTF8String);
    }
}
