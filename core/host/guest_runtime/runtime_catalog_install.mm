// Part of core/host/guest_runtime.mm: Ios32Runtime: the catalog, building an app's image, and installing from an .ipa.
+ (NSArray<Ios32AppEntry*>*)catalog {
    static NSArray<Ios32AppEntry*>* cached = nil;
    static NSString* stamp = nil;

    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* user_root = userAppsRoot();
    // Made whether or not anything is in it. A person cannot put an app into a
    // directory that does not exist, and an empty Documents shows nothing at
    // all in the Files app -- so the directory itself is the instruction.
    // A standalone app's is in its bundle and there already.
    [fm createDirectoryAtPath:user_root
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    // Images live in images, outside the bundles, and are never backed up.
    makeImagesRoot();
    // MIGRATION: the library store first, which moves an earlier host's lib/vN
    // up to where the links made below point (once per process), then the
    // images an earlier host wrote into the bundles. See migrations.mm.
    sharedLibraryDirectory();
    moveImagesOutOfBundles(fm, user_root);
    NSString* now = userAppsStamp(fm, user_root);
    if (cached && [now isEqualToString:stamp]) return cached;

    // One root, and it is the person's. The host used to ship a staged copy of
    // every app in the tree it was built from and list those first; it ships
    // none now, so a fresh install lists nothing until somebody adds something.
    // What that costs is a launcher whose first screen is empty, and what it
    // buys is that the path an added app takes -- add, convert, run -- is the
    // only path there is, and so the one that is exercised every time rather
    // than the one nobody was on.
    NSMutableArray<Ios32AppEntry*>* found = [NSMutableArray array];
    // Which identifiers are already spoken for. Two bundles can carry the same
    // CFBundleIdentifier, and the identifier is what names a guest's own
    // directories -- so the second one to be met cannot be run under any
    // circumstances without being handed the first one's save data. It used to
    // be a built-in app that a copy could collide with; now it can only be
    // another of the person's own, which is the case this has to catch,
    // because both of them are deletable and the launcher has to be able to
    // say which is which.
    NSMutableSet<NSString*>* claimed = [NSMutableSet set];

    NSArray<NSString*>* listed = [fm contentsOfDirectoryAtPath:user_root error:nil];
    for (NSString* name in [listed sortedArrayUsingSelector:@selector(compare:)]) {
        // A .app directory and nothing else: an .ipa is not unpacked here, and
        // the guest data sitting one directory over is not an app either.
        if (![name.pathExtension isEqualToString:@"app"]) continue;
        NSString* dir = [user_root stringByAppendingPathComponent:name];
        BOOL is_dir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&is_dir] || !is_dir) continue;

        NSDictionary* info = [NSDictionary
            dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"Info.plist"]];
        // CFBundleIdentifier, and the directory's own name when the bundle
        // names none. This is what the guest's directories are called, so it
        // has to be stable across launches and unique among the apps here -- a
        // name in a directory is both, because the file system enforces it.
        NSString* ident = info[@"CFBundleIdentifier"];
        // A separator or a leading dot in it would be taken as structure by
        // every stringByAppendingPathComponent this ends up in, and one of
        // those makes the guest's Documents somewhere above Documents. Nothing
        // legitimate spells an identifier that way.
        if (![ident isKindOfClass:NSString.class] || !ident.length ||
            [ident rangeOfString:@"/"].location != NSNotFound ||
            [ident hasPrefix:@"."]) {
            ident = name.stringByDeletingPathExtension;
        }

        // Shadowing is looked at first: an identifier another bundle here has
        // already claimed cannot be run, lowered or not, because it would be
        // handed that other app's directories. The scan is in name order, so
        // which copy wins is at least the same answer every launch.
        NSString* img = imagePathFor(dir);
        NSString* exe = bundleExecutable(dir);
        Ios32AppState state = Ios32AppStateReady;
        if ([claimed containsObject:ident]) state = Ios32AppStateShadowed;
        // The binary as well as the image: a stand-in this host has learned
        // about since the app was converted is only visible by asking the
        // app's own symbol table. See imageIsCurrent. Then whether the image
        // was built from this bundle's executable at all, since replacing the
        // bundle no longer takes the image with it, and whether the libraries
        // it linked are current. See image_store.mm.
        else if (!imageIsCurrent(img, exe) || !imageMatchesBundle(dir, exe) ||
                 !librariesAreCurrent(dir))
            state = Ios32AppStateNotLowered;
        [claimed addObject:ident];

        [found addObject:[[Ios32AppEntry alloc]
                             initWithIdentifier:ident
                                          title:bundleTitle(dir, info,
                                                            name.stringByDeletingPathExtension)
                                   iconFilePath:bundleIcon(dir, info)
                                      directory:dir
                                        version:bundleVersion(info)
                               architectureName:imageArch(img)
                                          state:state]];
    }
    // A directory pruned may have been the last to link a library. Left to
    // the conversion when one is under way; see collectUnusedLibraries.
    if (pruneOrphanImages(fm, listed) && !g_building) collectUnusedLibraries();
    pruneOrphanOverlays(fm, listed ? claimed : nil,
                        [self isRunning] ? [self runningApp].identifier : nil);

    stamp = [now copy];
    cached = [found sortedArrayUsingComparator:^NSComparisonResult(Ios32AppEntry* a,
                                                                   Ios32AppEntry* b) {
        return [a.title localizedStandardCompare:b.title];
    }];
    return cached;
}

+ (BOOL)isStandalone {
    return standaloneAppsRoot() != nil;
}

+ (void)readAhead {
    ObjCBridge::readProtocolsAhead();
}

+ (NSUserDefaults*)hostDefaults {
    if (standaloneAppsRoot()) keepHostDefaultsApart();
    return hostDefaults();
}

+ (BOOL)removeApp:(Ios32AppEntry*)app error:(NSString**)error {
    if ([self isRunning] && [[self runningApp].directory isEqualToString:app.directory]) {
        if (error) *error = @"it is running";
        return NO;
    }
    NSError* err = nil;
    if (![NSFileManager.defaultManager removeItemAtPath:app.directory error:&err]) {
        if (error) *error = err.localizedDescription;
        return NO;
    }
    // And its images, which are not in the bundle, and then the library
    // images no app links now. One another app shares stays.
    [NSFileManager.defaultManager removeItemAtPath:imageDirectoryFor(app.directory) error:nil];
    // And its bundle overlay, when a launch built one. Its files are second
    // names of the bundle's own files -- hard links -- so the bundle's bytes
    // stay on the disk for as long as the overlay does, whatever happened to
    // the bundle. See moddedBundlePath.
    if (app.identifier.length) {
        [NSFileManager.defaultManager removeItemAtPath:bundleOverlayRoot(app.identifier)
                                                 error:nil];
    }
    if (!g_building) collectUnusedLibraries();
    // Nothing to invalidate by hand: the directory this was in has a new
    // modification time, which is what the next catalog compares against.
    logf("ios32: removed %s", app.directory.UTF8String);
    return YES;
}

+ (BOOL)isBuildingImage {
    return g_building;
}

// The system libraries an app of the time linked that no host framework can
// stand in for, built from their source for armv7 and shipped in the
// launcher's bundle -- see tools/guestlibs. libxml2 is the first: an app reads
// its tree as memory, node->children and node->next, and only a 32-bit build
// of the library lays a node out the way the app was compiled to read it.
//
// Each is loaded only for an app that binds to it and did not bring a copy of
// its own, after the app's own libraries, so that the app's copy is the one
// its names resolve to whenever it has one. What a bind records is the last
// component of the install name, so that is what is matched.
static const struct {
    const char* install_name;
    NSString* resource;  // NAME.guestlib in the bundle
} kShippedLibraries[] = {
    {"libxml2.2.dylib", @"libxml2.2"},
};

// A .guestlib is the library gzipped; see tools/guestlibs/build_libxml2.sh
// for why it is not shipped as it is.
static NSData* gunzipped(NSData* gz) {
    z_stream z = {};
    if (inflateInit2(&z, 16 + MAX_WBITS) != Z_OK) return nil;
    NSMutableData* out = [NSMutableData dataWithLength:gz.length * 3];
    z.next_in = const_cast<Bytef*>(static_cast<const Bytef*>(gz.bytes));
    z.avail_in = static_cast<uInt>(gz.length);
    int r = Z_OK;
    while (r == Z_OK) {
        if (z.total_out == out.length) out.length *= 2;
        z.next_out = static_cast<Bytef*>(out.mutableBytes) + z.total_out;
        z.avail_out = static_cast<uInt>(out.length - z.total_out);
        r = inflate(&z, Z_NO_FLUSH);
    }
    inflateEnd(&z);
    if (r != Z_STREAM_END) return nil;
    out.length = z.total_out;
    return out;
}

static bool bindsTo(const Image& img, std::string_view lib) {
    const ImageBind* b = img.binds();
    for (uint32_t i = 0; i < img.bindCount(); ++i)
        if (img.str(b[i].lib_off) == lib) return true;
    return false;
}

static std::string_view lastPathComponent(std::string_view path) {
    const size_t slash = path.rfind('/');
    return slash == std::string_view::npos ? path : path.substr(slash + 1);
}

// Converts the library at `src`, called `lib_name` in the store, and leaves the
// app's link to its image at `called`.i32 in `links`. One that cannot be is said
// and left out.
static void linkConvertedLibrary(NSString* src, NSString* lib_name, NSString* links, NSString* called,
                                 BlockProgress* progress) {
    NSData* lib = executableBytes(src, nil);
    if (!lib) {
        logf("ios32: convert %s: could not be read", called.UTF8String);
        return;
    }
    // Shared by content. Two apps that ship the same libswiftCore -- which is
    // every Swift app built against the same toolchain -- would otherwise each
    // carry 15 MB of the same image. The entry is NAME-DIGEST.i32, so a library
    // that differs by a byte gets its own; see storedLibraryName. One built by
    // an older format or lowering is built again; see libraryImageIsCurrent.
    NSString* key = storedLibraryName(lib_name, lib);
    NSString* shared = [sharedLibraryDirectory() stringByAppendingPathComponent:key];
    NSString* dst = [links stringByAppendingPathComponent:[called stringByAppendingPathExtension:@"i32"]];
    std::string lib_err;
    if (!storeLibrary(shared, lib, progress, &lib_err)) {
        logf("ios32: convert %s: %s", called.UTF8String, lib_err.c_str());
        return;
    }
    // What the app points at. A link and not a copy -- the whole point.
    //
    // Relative, and that is not a style choice: a data container's path carries
    // a UUID that changes when the app is reinstalled, and an absolute link
    // written before the move points at a directory that no longer exists.
    // Every one of the fifteen went dangling that way, and the launch that
    // followed reported "no IR at pc" from inside a library it had never
    // actually loaded.
    NSString* relative = [@"../../lib" stringByAppendingPathComponent:key];
    if (called.pathComponents.count > 1) {
        [NSFileManager.defaultManager createDirectoryAtPath:dst.stringByDeletingLastPathComponent
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        for (NSUInteger up = called.pathComponents.count; up > 1; --up)
            relative = [@".." stringByAppendingPathComponent:relative];
    }
    unlink(dst.UTF8String);
    if (symlink(relative.UTF8String, dst.UTF8String) != 0) {
        logf("ios32: convert %s: could not link to the shared image: %s", called.UTF8String,
             strerror(errno));
    }
}

+ (void)buildImageFor:(Ios32AppEntry*)app
             progress:(void (^)(NSString*, float))progress
           completion:(void (^)(BOOL, Ios32BuildFailure, NSString*))completion {
    if (app.state != Ios32AppStateNotLowered) {
        completion(NO, Ios32BuildFailureOther,
                   app.state == Ios32AppStateShadowed
                       ? @"another app here already has this bundle identifier"
                       : @"this app already has an image");
        return;
    }
    if (g_building) {
        completion(NO, Ios32BuildFailureOther, @"another app is being converted");
        return;
    }
    // An install may be about to swap the very bundle this would write its
    // image into, which would leave the image in the directory that is thrown
    // away.
    if (g_installing) {
        completion(NO, Ios32BuildFailureOther, @"an app is being added");
        return;
    }
    // The guest holds the main thread and a heap of its own, and the build
    // wants a quarter of a gigabyte beside it for the largest app staged.
    if ([self isRunning]) {
        completion(NO, Ios32BuildFailureOther, @"an app is running");
        return;
    }
    NSString* exe = bundleExecutable(app.directory);
    if (!exe) {
        completion(NO, Ios32BuildFailureNoExecutable, app.directory.lastPathComponent);
        return;
    }

    // What the build said about itself is the only account of a conversion
    // that went wrong on someone else's phone.
    redirectLogToFile();
    g_building = YES;

    // Held across the whole build, so that leaving for the Files app or simply
    // putting the phone down does not suspend it half way. iOS gives about
    // thirty seconds of it; a large app wants longer than that, and what
    // covers the rest is the temporary name below.
    //
    // Both the expiration handler and the completion run on the main thread,
    // which is what makes ending it exactly once safe to write this plainly.
    __block UIBackgroundTaskIdentifier assertion = UIBackgroundTaskInvalid;
    assertion = [UIApplication.sharedApplication
        beginBackgroundTaskWithName:@"ios32.convert"
                  expirationHandler:^{
                      // Not optional: an assertion still held when the time
                      // runs out is itself what kills the process.
                      logf("ios32: convert: background time ran out");
                      if (assertion != UIBackgroundTaskInvalid) {
                          [UIApplication.sharedApplication endBackgroundTask:assertion];
                          assertion = UIBackgroundTaskInvalid;
                      }
                  }];

    // In images/X_app rather than in the bundle; see userImagesRoot.
    NSString* image_dir = imageDirectoryFor(app.directory);
    [NSFileManager.defaultManager createDirectoryAtPath:image_dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSString* final_path = imagePathFor(app.directory);
    // Beside the real one rather than in tmp, so the move at the end is a
    // rename within one file system and cannot half happen.
    NSString* part_path = [final_path stringByAppendingPathExtension:@"part"];
    NSString* name = app.directory.lastPathComponent;
    logf("ios32: converting %s from %s", name.UTF8String, exe.lastPathComponent.UTF8String);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSError* read_err = nil;
            NSData* macho = executableBytes(exe, &read_err);
            CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
            uint64_t before = physFootprint();
            BlockProgress sink;
            sink.sink = progress;
            // Seeded, so that a build which never reaches its first tick still
            // reports a figure rather than nothing.
            sink.peak = before;
            std::string err;

            bool ok = macho != nil;
            if (!ok) {
                err = read_err ? read_err.localizedDescription.UTF8String
                               : "the executable could not be read";
            } else {
                ok = convertInto(part_path, macho, &sink, &err);
            }
            // The app's own Frameworks, each into an image of its own. Swift
            // apps carry their runtime here -- fifteen libraries for
            // one of them, libswiftCore the largest at 6 MB -- and without
            // them every Swift symbol the app binds to is a trap it faults on.
            // One that will not build is logged and skipped rather than
            // failing the app: the launch reports what went unresolved, and
            // that names the library far better than a build error does.
            if (ok) {
                NSString* fw = [[exe stringByDeletingLastPathComponent]
                    stringByAppendingPathComponent:@"Frameworks"];
                // The links go in images/X_app/Frameworks, made afresh so a
                // library the bundle no longer ships leaves no link behind.
                NSString* fw_images = [image_dir stringByAppendingPathComponent:@"Frameworks"];
                [[NSFileManager defaultManager] removeItemAtPath:fw_images error:nil];
                [[NSFileManager defaultManager] createDirectoryAtPath:fw_images
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
                NSArray<NSString*>* files =
                    [[NSFileManager defaultManager] contentsOfDirectoryAtPath:fw
                                                                        error:nil];
                for (NSString* file in files) {
                    NSString* src = nil;
                    // What the app's link and the store's entry are called.
                    NSString* lib_name = nil;
                    if ([file.pathExtension isEqualToString:@"dylib"]) {
                        src = [fw stringByAppendingPathComponent:file];
                        lib_name = file.stringByDeletingPathExtension;
                    } else if ([file.pathExtension isEqualToString:@"framework"]) {
                        // And an embedded framework, which is how an app of
                        // iOS 8 on carries its own libraries: one's playback,
                        // API and creation code are three of its fifteen, and
                        // every symbol the app took from them was an
                        // unimplemented import. The binary is the bundle's
                        // CFBundleExecutable; the image goes beside the
                        // dylibs' under the bundle's own name, so that a
                        // framework and a dylib of the same name cannot take
                        // one image between them.
                        NSString* bundle = [fw stringByAppendingPathComponent:file];
                        NSDictionary* info = [NSDictionary
                            dictionaryWithContentsOfFile:
                                [bundle stringByAppendingPathComponent:@"Info.plist"]];
                        NSString* binary = [info[@"CFBundleExecutable"] isKindOfClass:[NSString class]]
                                               ? info[@"CFBundleExecutable"]
                                               : file.stringByDeletingPathExtension;
                        src = [bundle stringByAppendingPathComponent:binary];
                        lib_name = file;
                    } else {
                        continue;
                    }
                    linkConvertedLibrary(src, lib_name, fw_images, lib_name, &sink);
                }
                // And the ones it ships elsewhere, each under its own path.
                NSString* loose_images = [image_dir stringByAppendingPathComponent:@"Libraries"];
                [[NSFileManager defaultManager] removeItemAtPath:loose_images error:nil];
                [[NSFileManager defaultManager] createDirectoryAtPath:loose_images
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
                NSString* bundle_dir = [exe stringByDeletingLastPathComponent];
                for (NSString* file in looseLibraries(bundle_dir)) {
                    @autoreleasepool {
                        linkConvertedLibrary([bundle_dir stringByAppendingPathComponent:file],
                                             file.lastPathComponent.stringByDeletingPathExtension, loose_images,
                                             file, &sink);
                    }
                }
            }
            if (ok && rename(part_path.UTF8String, final_path.UTF8String) != 0) {
                err = std::string("could not put the image in place: ") + strerror(errno);
                ok = false;
            }
            // What it was built from, so a bundle replaced later is noticed;
            // see imageMatchesBundle. The file's bytes, whatever was made of
            // them to convert; hashed here, where they are mostly in memory and
            // the time is small beside the build's.
            if (ok) {
                NSData* stored = [NSData dataWithContentsOfFile:exe
                                                        options:NSDataReadingMappedIfSafe
                                                          error:nil];
                recordImageSource(app.directory, exe, stored ? sha256Hex(stored) : nil);
            }
            // A part file left behind would be built over next time anyway,
            // but it is the size of an image.
            if (!ok) unlink(part_path.UTF8String);
            // The links were made afresh, so a library this app no longer
            // ships -- or one a failed conversion built and never linked --
            // may be one nothing links now. Here rather than on the main
            // thread, because nothing else collects while this runs.
            collectUnusedLibraries();

            logf("ios32: convert %s: %s in %.1f s, footprint %llu -> %llu MB",
                 name.UTF8String, ok ? "built" : err.c_str(),
                 CFAbsoluteTimeGetCurrent() - began,
                 static_cast<unsigned long long>(before >> 20),
                 static_cast<unsigned long long>(sink.peak >> 20));

            Ios32BuildFailure reason =
                ok ? Ios32BuildFailureNone : classifyBuildFailure(err);
            NSString* detail = ok ? nil : @(err.c_str());
            // After every tick, without having to be made so: the ticks went
            // to this same queue from this same thread, and it takes them in
            // order. A completion that overtook one would leave the row with a
            // progress bar and nothing driving it.
            dispatch_async(dispatch_get_main_queue(), ^{
                g_building = NO;
                if (assertion != UIBackgroundTaskInvalid) {
                    [UIApplication.sharedApplication endBackgroundTask:assertion];
                    assertion = UIBackgroundTaskInvalid;
                }
                completion(ok, reason, detail);
            });
        }
    });
}

+ (BOOL)isInstallingApp {
    return g_installing;
}

+ (void)installAppFromIpa:(NSURL*)url
                 progress:(void (^)(float))progress
               completion:(void (^)(BOOL, Ios32InstallFailure, NSString*, NSString*,
                                    BOOL))completion {
    // The three things that want the whole phone. A guest is the one that
    // matters most: the bundle this may be about to replace is one a running
    // guest is still reading its own resources out of.
    NSString* busy = nil;
    if ([self isRunning]) busy = @"an app is running";
    else if (g_building) busy = @"an app is being converted";
    else if (g_installing) busy = @"another app is being added";
    if (busy) {
        completion(NO, Ios32InstallFailureBusy, busy, nil, NO);
        return;
    }

    // Taken before the queue below and given back after it: the grant belongs
    // to the URL rather than to a thread, and it has to be balanced exactly
    // once -- which is easiest to see when both ends are on the main thread.
    // NO here is not a failure: a URL that is not security-scoped, which is
    // what a copy in our own Inbox is, simply does not need one.
    BOOL scoped = [url startAccessingSecurityScopedResource];

    redirectLogToFile();
    g_installing = YES;

    // The same assertion the conversion holds, for the same reason: a
    // gigabyte-sized .ipa takes longer than the few seconds iOS gives an app
    // that has just been left, and the person leaves as soon as they have
    // picked the file.
    __block UIBackgroundTaskIdentifier assertion = UIBackgroundTaskInvalid;
    assertion = [UIApplication.sharedApplication
        beginBackgroundTaskWithName:@"ios32.install"
                  expirationHandler:^{
                      logf("ios32: install: background time ran out");
                      if (assertion != UIBackgroundTaskInvalid) {
                          [UIApplication.sharedApplication endBackgroundTask:assertion];
                          assertion = UIBackgroundTaskInvalid;
                      }
                  }];

    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* user_root = userAppsRoot();
    [fm createDirectoryAtPath:user_root
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    // Filled beside the apps rather than in tmp, so that putting it in place
    // is a rename within one file system and cannot half happen. The leading
    // dot is what keeps it out of the way meanwhile: the catalog ignores any
    // name that is not a .app, and the Files app does not show it at all.
    NSString* staging = [user_root stringByAppendingPathComponent:@".incoming"];
    // A previous install that was killed outright -- by the background time
    // running out, or by jetsam -- is the only way one of these survives.
    [fm removeItemAtPath:staging error:nil];

    logf("ios32: installing from %s", url.lastPathComponent.UTF8String);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
            Ios32InstallFailure reason = Ios32InstallFailureNone;
            NSString* detail = nil;
            NSString* installed = nil;
            BOOL replaced = NO;
            // For the log rather than for the person: an install that went
            // wrong on someone else's phone is only ever read about here, and
            // "failed" alone does not say which refusal it was.
            const char* refusal = "failed";
            // Members installed damaged, as far as they decoded. Logged for
            // the same reason: a sound that never plays or a picture that is
            // half there is what the person sees next, and this is the one
            // place that says it was the archive.
            std::vector<std::string> damaged;
            // And members left out, or written over, because this volume
            // holds another spelling of their path as the same file.
            std::vector<std::string> shadowed;

            NSError* err = nil;
            if (![fm createDirectoryAtPath:staging
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:&err]) {
                reason = Ios32InstallFailureWriteFailed;
                detail = err.localizedDescription;
            }

            if (reason == Ios32InstallFailureNone) {
                // __block only so that the accessor below can take its
                // address; it runs on this thread, before the coordinator
                // returns, so this stays a stack object throughout.
                __block BlockUnzipProgress sink;
                sink.sink = progress;
                __block const Ios32UnzipResult* result = nullptr;
                // Coordinated rather than simply opened: an .ipa the person
                // keeps in iCloud Drive may not be on the phone at all, and
                // reading it uncoordinated finds a placeholder of nothing.
                // The accessor runs on this thread before the call returns.
                NSFileCoordinator* coordinator =
                    [[NSFileCoordinator alloc] initWithFilePresenter:nil];
                NSError* coord_err = nil;
                [coordinator coordinateReadingItemAtURL:url
                                                options:0
                                                  error:&coord_err
                                             byAccessor:^(NSURL* readable) {
                                                 result = ios32_unzip_extract(
                                                     readable.path.UTF8String,
                                                     staging.UTF8String,
                                                     &BlockUnzipProgress::told, &sink);
                                             }];
                [coordinator release];

                if (coord_err || !result) {
                    reason = Ios32InstallFailureUnreadable;
                    detail = coord_err.localizedDescription;
                } else if (result->status != IOS32_UNZIP_OK) {
                    reason = installFailure(result->status);
                    refusal = ios32_unzip_status_name(result->status);
                    detail = result->detail.len ? @(result->detail.text) : nil;
                } else {
                    installed = @(result->name.text);
                    for (size_t i = 0; i < result->damaged_count; ++i)
                        damaged.emplace_back(result->damaged[i].text, result->damaged[i].len);
                    for (size_t i = 0; i < result->shadowed_count; ++i)
                        shadowed.emplace_back(result->shadowed[i].text, result->shadowed[i].len);
                }
                ios32_unzip_result_free(result);
            }

            if (installed && !usableBundleName(installed)) {
                reason = Ios32InstallFailureUnsafe;
                detail = installed;
                installed = nil;
            }

            if (installed) {
                NSString* final_path =
                    [user_root stringByAppendingPathComponent:installed];
                replaced = [fm fileExistsAtPath:final_path];
                // RENAME_SWAP rather than delete-then-rename: the two paths
                // change places in one step, so there is no moment when the
                // app a person already had is gone and the new one is not yet
                // there -- and what is left under the staging name afterwards
                // is the old bundle, ready to be thrown away.
                int rc = replaced ? renamex_np(staging.fileSystemRepresentation,
                                               final_path.fileSystemRepresentation,
                                               RENAME_SWAP)
                                  : rename(staging.fileSystemRepresentation,
                                           final_path.fileSystemRepresentation);
                if (rc != 0) {
                    reason = errno == ENOSPC ? Ios32InstallFailureOutOfSpace
                                             : Ios32InstallFailureWriteFailed;
                    detail = @(strerror(errno));
                    installed = nil;
                    replaced = NO;
                }
            }

            // Whatever is under the staging name now: a half-extracted bundle
            // after a failure, or the bundle that was just replaced.
            [fm removeItemAtPath:staging error:nil];
            // Deleted whether or not it worked: it is iOS's copy of the
            // person's file, made for this one call, and the original is still
            // wherever they picked it from.
            if (isInboxCopy(url)) [fm removeItemAtPath:url.path error:nil];

            logf("ios32: install %s: %s%s%s in %.1f s",
                 url.lastPathComponent.UTF8String,
                 installed ? installed.UTF8String : refusal,
                 detail ? " " : "", detail ? detail.UTF8String : "",
                 CFAbsoluteTimeGetCurrent() - began);
            if (installed && !shadowed.empty()) {
                std::string shown;
                for (size_t i = 0; i < shadowed.size() && i < 3; ++i)
                    shown += (i ? ", " : "") + shadowed[i];
                if (shadowed.size() > 3) shown += ", ...";
                logf("ios32: install %s: %zu member%s whose path another member has in "
                     "different case, which is one file on this volume, not kept: %s",
                     installed.UTF8String, shadowed.size(), shadowed.size() == 1 ? "" : "s",
                     shown.c_str());
            }
            if (installed && !damaged.empty()) {
                std::string shown;
                for (size_t i = 0; i < damaged.size() && i < 3; ++i)
                    shown += (i ? ", " : "") + damaged[i];
                if (damaged.size() > 3) shown += ", ...";
                logf("ios32: install %s: %zu damaged member%s installed as far as %s: %s",
                     installed.UTF8String, damaged.size(), damaged.size() == 1 ? "" : "s",
                     damaged.size() == 1 ? "it decoded" : "they decoded", shown.c_str());
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                g_installing = NO;
                if (scoped) [url stopAccessingSecurityScopedResource];
                if (assertion != UIBackgroundTaskInvalid) {
                    [UIApplication.sharedApplication endBackgroundTask:assertion];
                    assertion = UIBackgroundTaskInvalid;
                }
                completion(reason == Ios32InstallFailureNone, reason, detail, installed,
                           replaced);
            });
        }
    });
}
