// Part of core/src/bridge/objc_bridge.mm: the guest's container and paths, capture and location access, import libraries, substituted classes, and a quiet StoreKit.
namespace {

// Something that is not a link where one of the home's links belongs, and
// what becomes of it.
//
// The home is one directory for every guest, made again before each launch,
// and a link in it can be gone by the next one: a guest that moved its
// Documents away took the link, the next thing to ask where Documents is made
// a directory of that name, and what was written there afterwards is in the
// link directory and in nobody's container. The launch that found it used to
// say so and give up -- for that guest and for every guest after it, until
// the link directory was emptied by a restart -- and a guest given up on is
// handed the launcher's own long paths, which is the outcome the home exists
// to prevent.
//
// So what is there is moved to where it belongs and the link is made. Whose
// it is, is read from the note the last guest to be given the home left
// beside it (see setGuestContainer): a directory's contents go into that
// guest's own half -- its Documents for Documents -- and nothing already
// there is written over. A name both have is put aside instead, under
// "Left in home" beside the guest's Documents and Library, where a person can
// reach it and no guest is shown it. With no note there is no telling whose
// it was, and all of it is put aside, under the guest now starting. Only an
// empty directory is simply taken away.
struct HomeLeftover {
    NSUInteger moved = 0, aside = 0, failed = 0;
};

// `name` in `dir`, or the first of "name 2", "name 3" ... that nothing has.
NSString* freeNameIn(NSFileManager* fm, NSString* dir, NSString* name) {
    NSString* at = [dir stringByAppendingPathComponent:name];
    for (int n = 2; [fm attributesOfItemAtPath:at error:nil]; ++n) {
        at = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d", name, n]];
    }
    return at;
}

// Moves `item` into `aside` under its own name, or the nearest free one.
bool putAside(NSFileManager* fm, NSString* item, NSString* aside) {
    return [fm createDirectoryAtPath:aside
               withIntermediateDirectories:YES
                                attributes:nil
                                     error:nil] &&
           [fm moveItemAtPath:item
                       toPath:freeNameIn(fm, aside, item.lastPathComponent)
                        error:nil];
}

// Everything in `from` into `into`: what `into` has no name for is moved
// there, a directory both have is gone into, and anything else both have is
// put aside. `from` is removed when it has been emptied.
void mergeLeftover(NSFileManager* fm, NSString* from, NSString* into, NSString* aside,
                   HomeLeftover* count) {
    for (NSString* name in [fm contentsOfDirectoryAtPath:from error:nil]) {
        NSString* item = [from stringByAppendingPathComponent:name];
        NSString* dest = [into stringByAppendingPathComponent:name];
        NSDictionary* theirs = [fm attributesOfItemAtPath:dest error:nil];
        if (!theirs) {
            if ([fm moveItemAtPath:item toPath:dest error:nil]) ++count->moved;
            else ++count->failed;
            continue;
        }
        NSDictionary* mine = [fm attributesOfItemAtPath:item error:nil];
        if ([mine.fileType isEqualToString:NSFileTypeDirectory] &&
            [theirs.fileType isEqualToString:NSFileTypeDirectory]) {
            mergeLeftover(fm, item, dest, [aside stringByAppendingPathComponent:name], count);
            continue;
        }
        if (putAside(fm, item, aside)) ++count->aside;
        else ++count->failed;
    }
    ::rmdir(from.fileSystemRepresentation);
}

// Clears `link`, which is not a link, out of the way of one. `theirs` is the
// directory it should have led to and `kept` the "Left in home" of the guest
// it was written for, or `theirs` is nil and `kept` the starting guest's when
// nobody knows. False when something is still there afterwards.
bool clearHomeLeftover(NSFileManager* fm, NSString* link, NSString* theirs, NSString* kept) {
    NSDictionary* had = [fm attributesOfItemAtPath:link error:nil];
    const bool directory = [had.fileType isEqualToString:NSFileTypeDirectory];
    NSString* aside = [kept stringByAppendingPathComponent:link.lastPathComponent];
    HomeLeftover count;
    if (directory && [fm contentsOfDirectoryAtPath:link error:nil].count == 0) {
        ::rmdir(link.fileSystemRepresentation);
    } else if (directory && theirs &&
               [fm createDirectoryAtPath:theirs
                   withIntermediateDirectories:YES
                                    attributes:nil
                                         error:nil]) {
        mergeLeftover(fm, link, theirs, aside, &count);
    } else if (putAside(fm, link, kept)) {
        ++count.aside;
    } else {
        ++count.failed;
    }
    const bool cleared = ![fm attributesOfItemAtPath:link error:nil];
    NSLog(@"ios32: %@ was %@ and not a link: %lu item(s) moved into %@, %lu put aside "
          @"under %@, %lu left%@",
          link, directory ? @"a directory" : @"a file", (unsigned long)count.moved,
          theirs ?: @"nothing, whose it was being unknown", (unsigned long)count.aside, kept,
          (unsigned long)count.failed, cleared ? @"; the link is made again" : @"");
    return cleared;
}

// The guest the home was last made for, from the note beside it, or nil: no
// note, or one that names no data directory in this container.
NSString* lastGuestOfHome(NSFileManager* fm, NSString* container, NSString* home) {
    NSString* who = [[NSString stringWithContentsOfFile:[container stringByAppendingString:@".id"]
                                               encoding:NSUTF8StringEncoding
                                                  error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!who.length || [who hasPrefix:@"."] || [who rangeOfString:@"/"].length) return nil;
    BOOL dir = NO;
    NSString* data = [[home stringByAppendingPathComponent:@"Documents/data"]
        stringByAppendingPathComponent:who];
    return [fm fileExistsAtPath:data isDirectory:&dir] && dir ? who : nil;
}

}  // namespace

void ObjCBridge::openGuestKeychainForProbe(const std::string& bundle_id, const std::string& directory) {
    Ios32SetGuestKeychain(@(bundle_id.c_str()), @(directory.c_str()));
}

std::string ObjCBridge::whyNoHome(const void* error) {
    NSError* const e = (NSError*)error;
    return [e.domain isEqualToString:NSCocoaErrorDomain] && e.code == NSFileWriteOutOfSpaceError
               ? "There is not enough free space."
               : "The folders for this app's data could not be made.";
}

std::string ObjCBridge::setGuestContainer(const std::string& bundle_id) {
    // The shader pairs IOS32_GLSL_CORPUS keeps are this guest's from here.
    glslCorpusSetOrigin(bundle_id);
    guest_home_.clear();
    guest_home_kept_.clear();
    guest_home_kept_bundle_.clear();
    guest_home_refusal_said_ = false;
    host_home_.clear();
    host_home_real_.clear();
    // Cleared here and set again at the bottom, so that every path that gives
    // up in between leaves the guest with the host's preferences rather than
    // with a file it cannot write. See Ios32UserDefaults. The keychain is
    // cleared with them and for the same reason: what it degrades to is the
    // store that forgets, which is what every guest had before this.
    Ios32SetGuestPreferences(nil, nil, nil);
    Ios32SetGuestKeychain(nil, nil);
    // The iCloud key-value store too, which without a container is a store
    // in memory. See Ios32UbiquitousKeyValueStore.
    setGuestKeyValueStoreFile("");
    // And the last guest's web databases closed; see setWebSqlDirectory.
    setWebSqlDirectory("");
    // And no media directory until this guest's is known; see below.
    setGuestDeviceMediaDirectory("");
    // iOS only, for the reason the resource link is: on the macOS harness
    // NSHomeDirectory() is the person's own home directory, and a guest is
    // welcome to the harness's own Documents there rather than to a rearranged
    // corner of somebody's home.
    //
    // Unless the harness has said where: see planGuestContainerAt.
    NSString* home = nil;
    NSString* container = nil;
    const bool planned = !planned_host_home_.empty() && !planned_container_.empty();
    if (planned) {
        home = @(planned_host_home_.c_str());
        container = @(planned_container_.c_str());
    }
#if TARGET_OS_IPHONE
    if (!planned) home = NSHomeDirectory();
#endif
    if (!home || bundle_id.empty()) return {};
    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* ident = @(bundle_id.c_str());

    // How the host's container is divided. Documents is split first, into
    // `apps` for the bundles a person puts there, `data` for what the guests
    // write and `mods` for what a person puts in front of what a guest ships;
    // it is the one directory file sharing can reach, so it has to be all
    // three. Then one directory per bundle id inside each.
    //
    // A guest's own Documents and Library are halves of its `data` directory,
    // named the way the halves of its `mods` directory are named, so that the
    // two have one shape between them: `Library` in the one is put in front of
    // `Library` in the other, and a person reading either knows what they are
    // looking at. Spelled as a phone spells them, so the tree a person copies
    // off a device and the one they find here read the same. Caches,
    // Preferences and Application Support need no rule of their own -- they
    // are inside Library, and Library here is already this guest's.
    //
    // Library under `data` rather than under the launcher's own Library, where
    // it was, because file sharing does not show Library and a guest's is the
    // directory a person most needs to reach: an app of this era downloads on
    // its first run and keeps what it downloaded in Application Support, and
    // several of those first runs cannot be repeated -- the server they asked
    // is gone. Restoring a backup of one was impossible by hand before this.
    //
    // tmp is the exception and stays outside, because it is the one directory
    // whose contents are the guest's own business and are meant to be thrown
    // away; a person has no reason to see it and every reason not to.
    //
    // Earlier hosts named and placed some of these differently; the host
    // moves those before this runs (migrateGuestDirectories).
    //
    // Asked for any guest, because the last one's are wanted too when it left
    // something where a link belongs: see clearHomeLeftover.
    //
    // A standalone app has none of this: the container is the app's, laid out
    // as the system lays one out, and only what a device kept outside it --
    // the keychain, the media -- is in the host's directory in Library.
    const bool whole = guest_has_container_;
    NSDictionary<NSString*, NSString*>* (^halvesOf)(NSString*) =
        ^NSDictionary<NSString*, NSString*>*(NSString* who) {
        if (whole)
            return @{@"Documents" : @"Documents", @"Library" : @"Library", @"tmp" : @"tmp"};
        NSString* data = [@"Documents/data" stringByAppendingPathComponent:who];
        return @{
            @"Documents" : [data stringByAppendingPathComponent:@"Documents"],
            @"Library" : [data stringByAppendingPathComponent:@"Library"],
            @"tmp" : [@"tmp" stringByAppendingPathComponent:who],
        };
    };
    NSString* data = whole ? @(kStandaloneStore)
                           : [@"Documents/data" stringByAppendingPathComponent:ident];
    NSDictionary<NSString*, NSString*>* layout = halvesOf(ident);

    // A directory of links rather than the real directories, for two reasons.
    // The guest builds paths by concatenation -- NSHomeDirectory() with
    // "/Documents" put on the end is how a good half of these apps find their
    // saves, and no interception reaches an app doing its own string work --
    // so the guest's home has to be a directory whose Documents really is its
    // Documents. And it has to be short: see setGuestBundlePath and the
    // 199-byte buffer. Spelled out, this guest's Documents is 215 bytes in the
    // simulator before a filename goes in it; one character here, with the
    // resource link one character inside it, leaves nearly the room that
    // link does.
    //
    // One container for all guests rather than one each, rewritten before each
    // launch, because the runtime runs one guest at a time and refuses a
    // second -- so no guest ever reads the links another guest left.
#if TARGET_OS_IPHONE
    if (!planned) container = [guestLinkRoot() stringByAppendingPathComponent:@"h"];
#endif
    NSError* err = nil;
    NSDictionary* was = [fm attributesOfItemAtPath:container error:nil];
    // Anything there that is not the directory this made belongs to someone
    // else, and is not taken away from them.
    if (was && ![was.fileType isEqualToString:NSFileTypeDirectory]) {
        NSLog(@"ios32: %@ is not a directory; the guest has no home", container);
        return whyNoHome(nullptr);
    }
    if (!was && ![fm createDirectoryAtPath:container
              withIntermediateDirectories:NO
                               attributes:nil
                                    error:&err]) {
        NSLog(@"ios32: could not make %@ (%@); the guest has no home", container, err.localizedDescription);
        return whyNoHome((const void*)err);
    }

    // Whose the home was until now, read before anything in it is changed. In a
    // standalone app it was never another's, and there is no note.
    NSString* was_for = whole ? ident : lastGuestOfHome(fm, container, home);
    // IOS32_HOME_RELINK=0 gives up on a home with something in a link's place,
    // as every launch used to.
    const char* relink = getenv("IOS32_HOME_RELINK");
    const bool relinks = !(relink && strcmp(relink, "0") == 0);

    for (NSString* leaf in layout) {
        NSString* real = [home stringByAppendingPathComponent:layout[leaf]];
        // Made now rather than left to the first write: an app of this era
        // opens its save with fopen and reads a null back as "nothing saved
        // yet", so a missing directory is not an error it reports -- it is a
        // game that silently never remembers anything.
        if (![fm createDirectoryAtPath:real
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:&err]) {
            NSLog(@"ios32: could not make %@ (%@); the guest has no home", real, err.localizedDescription);
            return whyNoHome((const void*)err);
        }
        NSString* link = [container stringByAppendingPathComponent:leaf];
        NSDictionary* had = [fm attributesOfItemAtPath:link error:nil];
        if (had && ![had.fileType isEqualToString:NSFileTypeSymbolicLink]) {
            // Nothing but this side and the guests it runs makes anything in
            // the home, so what is here is a guest's, left when its link was
            // taken away. It goes to that guest and the link is made again.
            NSString* theirs =
                was_for ? [home stringByAppendingPathComponent:halvesOf(was_for)[leaf]] : nil;
            NSString* kept = [[home
                stringByAppendingPathComponent:
                    whole ? data
                          : [@"Documents/data" stringByAppendingPathComponent:was_for ?: ident]]
                stringByAppendingPathComponent:@"Left in home"];
            if (!relinks || !clearHomeLeftover(fm, link, theirs, kept)) {
                NSLog(@"ios32: %@ is not a link; the guest has no home", link);
                return whyNoHome(nullptr);
            }
            had = nil;
        }
        if (had) [fm removeItemAtPath:link error:nil];
        if (![fm createSymbolicLinkAtPath:link withDestinationPath:real error:&err]) {
            NSLog(@"ios32: could not link %@ -> %@ (%@); the guest has no home", link, real,
                  err.localizedDescription);
            return whyNoHome((const void*)err);
        }
    }

    // And the bundle, where a device kept it: beside Documents in the app's own
    // home. An app of this era reaches its resources as NSHomeDirectory() plus
    // "/Name.app/..." as readily as through NSBundle, and one that finds
    // nothing there may simply exit. Whatever .app link the last guest left is
    // taken out first: this container is shared, one guest at a time.
    //
    // But not one that leads to this guest's own bundle. The short link the
    // guest's paths are built on ends in .app too (see setGuestBundlePath),
    // and it is made before this runs: taken out with the last guest's, every
    // file in the bundle was a path to nothing, and every app that opened its
    // resources by path stopped at its first one.
    NSString* own = guest_bundle_path_.empty() ? nil : @(guest_bundle_path_.c_str());
    for (NSString* leaf in [fm contentsOfDirectoryAtPath:container error:nil]) {
        if (![leaf.pathExtension isEqualToString:@"app"]) continue;
        NSString* stale = [container stringByAppendingPathComponent:leaf];
        NSDictionary* had = [fm attributesOfItemAtPath:stale error:nil];
        if (![had.fileType isEqualToString:NSFileTypeSymbolicLink]) continue;
        NSString* to = [fm destinationOfSymbolicLinkAtPath:stale error:nil];
        if (own && [to isEqualToString:own]) continue;
        [fm removeItemAtPath:stale error:nil];
    }
    if (!guest_bundle_path_.empty()) {
        NSString* bundle = @(guest_bundle_path_.c_str());
        NSString* link = [container stringByAppendingPathComponent:bundle.lastPathComponent];
        if ([bundle.pathExtension isEqualToString:@"app"] &&
            ![fm fileExistsAtPath:link] &&
            ![fm createSymbolicLinkAtPath:link withDestinationPath:bundle error:&err]) {
            NSLog(@"ios32: could not link %@ -> %@ (%@); the bundle is not in the "
                   "guest's home",
                  link, bundle, err.localizedDescription);
        }
    }

    guest_home_ = container.UTF8String;
    host_home_ = home.UTF8String;
    NSString* resolved = home.stringByResolvingSymlinksInPath;
    if (![resolved isEqualToString:home]) host_home_real_ = resolved.UTF8String;
    // Where each link really leads, for an answer that has followed one. The
    // home itself too: the link directory may be a link of its own.
    guest_links_.clear();
    auto lead = [&](NSString* link) {
        char real[PATH_MAX];
        if (::realpath(link.fileSystemRepresentation, real))
            guest_links_.emplace_back(real, link.UTF8String);
    };
    for (NSString* leaf in [fm contentsOfDirectoryAtPath:container error:nil])
        lead([container stringByAppendingPathComponent:leaf]);
    lead(container);
    std::sort(guest_links_.begin(), guest_links_.end(),
              [](const auto& x, const auto& y) { return x.first.size() > y.first.size(); });
    // And for the paths the guest climbs out of one of them by.
    setGuestHomeLinks(container.UTF8String, guest_links_);
    // What the home is made of is read now, on the thread that made it, and
    // not by whichever of the guest's threads is first to remove a file.
    guestHomeEntry(guest_home_);
    // Whose the home is now, for the launch that finds something in it that
    // is not a link. Beside the home rather than in it: the guest lists its
    // home.
    if (!whole)
        [ident writeToFile:[container stringByAppendingString:@".id"]
                atomically:YES
                  encoding:NSUTF8StringEncoding
                     error:nil];
    // Where /var/mobile/Media is for this guest: beside its Documents and
    // Library in its data directory, and not linked into its home, which had
    // no such entry on a device. Named now and made when the guest first
    // names it; see guestDeviceMediaPath.
    setGuestDeviceMediaDirectory(
        [[home stringByAppendingPathComponent:data] stringByAppendingPathComponent:@"Media"]
            .fileSystemRepresentation);
    // The harness asked for the links; the stores below are the launcher's.
    if (planned) return {};
    // The guest's preferences go inside the Library half that has just been
    // made, under the name the guest already knows them by:
    // ~/Library/Preferences/<id>.plist. The real path is passed rather than the
    // guest's short one, because nothing here goes through the guest's own file
    // calls -- this side writes the plist itself. In a standalone app that file
    // is the preferences daemon's, and is written by it.
    NSString* library = [home stringByAppendingPathComponent:layout[@"Library"]];
    Ios32SetGuestPreferences(ident, library, whole ? ident : nil);
    // And its iCloud key-value store, where a device kept it: a file of the
    // container's own whether or not an account ever synchronised it.
    setGuestKeyValueStoreFile(
        [[[[library stringByAppendingPathComponent:@"SyncedPreferences"]
            stringByAppendingPathComponent:ident]
            stringByAppendingPathExtension:@"plist"] fileSystemRepresentation]);
    // Caches made now too, as Preferences is: a phone has Library/Caches from
    // the moment an app is installed, and an app that builds the path itself
    // and opens a file in it never makes the directory first. Application
    // Support and the rest are made when the guest asks where they are; see
    // guestContainerPath.
    [fm createDirectoryAtPath:[library stringByAppendingPathComponent:@"Caches"]
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    // And the keychain, beside Documents and Library rather than inside
    // Library, because a phone keeps it outside the app's container; see the
    // store. Not linked into the guest's home. A guest that has the system's
    // has no store here.
    NSString* keychain = [[home stringByAppendingPathComponent:data]
        stringByAppendingPathComponent:@"Keychain"];
    if (!system_keychain_) Ios32SetGuestKeychain(ident, keychain);
    // And its pages' Web SQL databases, where UIWebView kept them.
    setWebSqlDirectory([library stringByAppendingPathComponent:@"WebKit/Databases"]
                           .fileSystemRepresentation);
    NSLog(@"ios32: %@ writes to %@ (%lu bytes), which is %@, %@ and %@",
          ident, container, (unsigned long)guest_home_.size(), layout[@"Documents"],
          layout[@"Library"], layout[@"tmp"]);
    return {};
}

namespace {

// One keyword of a selector, `writeToFile` of -writeToFile:atomically:, and
// whether its argument is a file's path or URL by that name. An index path and
// a key path are neither, and are most of what ends in the word. The
// destination of a symbolic link is stored as it is written, as symlink's is.
bool keywordTakesPath(const char* from, const char* colon) {
    const size_t n = static_cast<size_t>(colon - from);
    auto ends = [&](const char* with) {
        const size_t w = strlen(with);
        return n >= w && strncmp(colon - w, with, w) == 0;
    };
    if (ends("IndexPath") || ends("KeyPath") || ends("keyPath") || ends("withDestinationPath"))
        return false;
    return ends("Path") || ends("File") || ends("URL") || ends("path") || ends("file");
}

bool standardisesPath(const char* selector) {
    for (const char* name : {"stringByStandardizingPath", "stringByResolvingSymlinksInPath",
                             "URLByStandardizingPath", "URLByResolvingSymlinksInPath"})
        if (strcmp(selector, name) == 0) return true;
    return false;
}

// The path or file URL `asked` with its way out of the guest's bundle taken as
// text, or nil for one to use as it stands. The caller's to release.
id foldedPathObject(id asked) {
    const bool url = [asked isKindOfClass:[NSURL class]];
    if (!url && ![asked isKindOfClass:[NSString class]]) return nil;
    if (url && ![(NSURL*)asked isFileURL]) return nil;
    NSString* path = url ? [(NSURL*)asked path] : (NSString*)asked;
    if ([path rangeOfString:@".." options:NSLiteralSearch].location == NSNotFound) return nil;
    // A string that is no file name has no such representation, and raises.
    char bytes[PATH_MAX];
    std::string folded;
    if (![path getFileSystemRepresentation:bytes maxLength:sizeof bytes] ||
        !guestHomeFoldedPath(bytes, &folded))
        return nil;
    return url ? [[NSURL alloc] initFileURLWithPath:@(folded.c_str())
                                        isDirectory:[(NSURL*)asked hasDirectoryPath]]
               : [[NSString alloc] initWithUTF8String:folded.c_str()];
}

}  // namespace

// See the header.
bool selectorTakesPath(const char* selector) {
    if (!selector) return false;
    const char* from = selector;
    for (const char* colon = strchr(from, ':'); colon; colon = strchr(from, ':')) {
        if (keywordTakesPath(from, colon)) return true;
        from = colon + 1;
    }
    return from == selector && standardisesPath(selector);
}

// See the header.
void ObjCBridge::foldPathArguments(CpuState& cpu, const void* cls, const void* sel,
                                   const char* selector) {
    const char* from = selector;
    uint32_t at = 0;
    for (const char* colon = strchr(from, ':'); colon; colon = strchr(from, ':'), ++at) {
        const bool path = keywordTakesPath(from, colon);
        from = colon + 1;
        if (!path) continue;
        const uint32_t slot = at < 2 ? 0 : cpu.sp() + (at - 2) * 4;
        const uint32_t word = at < 2 ? cpu.r[2 + at] : memory_.read<uint32_t>(slot);
        id asked = word ? (id)objectFor(word) : nil;
        // The words before it are taken to be one each. After a double they
        // are not, and what is read there is no string of the guest's.
        if (!asked || !messageable((const void*)asked)) continue;
        id folded = foldedPathObject(asked);
        if (!folded) continue;
        for (Class c = (Class)const_cast<void*>(cls); c; c = class_getSuperclass(c)) {
            if (!guest_imps_.count({(const void*)c, sel})) continue;
            [folded release];
            return;
        }
        // The pool's from here: the send may be another thread's than the
        // one whose turns the table's hold is measured by.
        const uint32_t handle = handleFor((void*)[folded autorelease]);
        if (at < 2) cpu.r[2 + at] = handle;
        else memory_.write<uint32_t>(slot, handle);
        static std::atomic<int> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 8)
            NSLog(@"ios32: -%s was given %@, which is %@ in the guest's home", selector, asked,
                  folded);
    }
}

// See the header.
void* ObjCBridge::foldedPathReceiver(void* receiver, const char* selector) {
    if (strchr(selector, ':') || !messageable(receiver)) return nullptr;
    // A relative path is standardised as text, and stays one.
    if ([(id)receiver isKindOfClass:[NSString class]] && ![(NSString*)(id)receiver isAbsolutePath])
        return nullptr;
    return (void*)foldedPathObject((id)receiver);
}

// See the header. linkat with AT_SYMLINK_FOLLOW rather than link, whose
// treatment of a target that is a symbolic link is the file system's choice.
char ObjCBridge::makeOverlayFileEntry(const char* target, const char* at) {
    if (!target || !at) return 0;
    if (::linkat(AT_FDCWD, target, AT_FDCWD, at, AT_SYMLINK_FOLLOW) == 0) return 'h';
    if (::symlink(target, at) == 0) return 's';
    return 0;
}

// See the header. Asked of the file system rather than of the text: a path
// reaches a link with a slash after it, through /private, relative to where
// the guest has changed to, or in another case on a volume that folds it, and
// every one of them is the same entry to the call about to be made.
bool ObjCBridge::guestHomeEntry(const std::string& asked) {
    if (guest_home_.empty() || asked.empty()) return false;
    // IOS32_HOME_GUARD=0 lets a guest move and remove them, as it could.
    static const bool off = [] {
        const char* v = getenv("IOS32_HOME_GUARD");
        return v && strcmp(v, "0") == 0;
    }();
    if (off) return false;
    // Read once for each guest, and again when the bundle's link is named
    // after the home was made, as the harness names it.
    if (guest_home_kept_.empty() || guest_home_kept_bundle_ != guest_bundle_short_) {
        guest_home_kept_.clear();
        guest_home_kept_bundle_ = guest_bundle_short_;
        auto keep = [&](const std::string& entry) {
            struct stat st {};
            if (::lstat(entry.c_str(), &st) != 0) return;
            guest_home_kept_.emplace_back(st.st_dev, st.st_ino);
            // And what a link leads to: the directory itself, by its own path.
            if (S_ISLNK(st.st_mode) && ::stat(entry.c_str(), &st) == 0)
                guest_home_kept_.emplace_back(st.st_dev, st.st_ino);
        };
        keep(guest_home_);
        for (const char* leaf : {"Documents", "Library", "tmp"})
            keep(guest_home_ + "/" + leaf);
        if (!guest_bundle_short_.empty()) keep(guest_bundle_short_);
        if (const size_t cut = guest_bundle_path_.find_last_of('/');
            cut != std::string::npos && guest_bundle_path_.size() > cut + 1) {
            // The link under the bundle's own name, when there is one.
            const std::string named = guest_home_ + guest_bundle_path_.substr(cut);
            struct stat st {};
            if (::lstat(named.c_str(), &st) == 0 && S_ISLNK(st.st_mode)) keep(named);
        }
    }
    // The entry the path names, not what it leads to: a slash at the end
    // would follow a link, and the link is what a move takes.
    std::string path = asked;
    while (path.size() > 1 && path.back() == '/') path.pop_back();
    struct stat st {};
    if (::lstat(path.c_str(), &st) != 0) return false;
    if (!S_ISLNK(st.st_mode) && !S_ISDIR(st.st_mode)) return false;
    for (const auto& [dev, ino] : guest_home_kept_)
        if (static_cast<uint64_t>(st.st_dev) == dev && static_cast<uint64_t>(st.st_ino) == ino)
            return true;
    return false;
}

void ObjCBridge::saidHomeEntryRefused(const char* by, const std::string& path) {
    if (guest_home_refusal_said_) return;
    guest_home_refusal_said_ = true;
    NSLog(@"ios32: the guest asked to move or remove %s (%s), which is one of the "
          @"directories its home is made of; refused as a device's sandbox refused it "
          @"(EPERM), and the home is left as it was",
          path.c_str(), by);
}

NSString* ObjCBridge::guestContainerPath(NSString* path) {
    if (guest_home_.empty() || !path.length) return path;
    NSString* mapped = nil;
    for (const std::string* host : {&host_home_, &host_home_real_}) {
        if (host->empty()) continue;
        NSString* prefix = @(host->c_str());
        if ([path isEqualToString:prefix]) {
            mapped = @(guest_home_.c_str());
        } else if ([path hasPrefix:[prefix stringByAppendingString:@"/"]]) {
            mapped = [@(guest_home_.c_str())
                stringByAppendingString:[path substringFromIndex:prefix.length]];
        }
        if (mapped) break;
    }
    if (!mapped) return path;
    // Made as it is handed over, rather than all of them up front: these
    // functions name directories nothing here has heard of -- Application
    // Support, Caches, whatever a later iOS adds -- and on a real phone every
    // one of them either exists already or is made by the first write. A guest
    // given the name of a directory that is not there gets a fopen that fails
    // for a reason it has nowhere to report.
    [NSFileManager.defaultManager createDirectoryAtPath:mapped
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    return mapped;
}

// What an app of this era finds in its environment, which is not what this
// process has in its own.
//
// Three routes read it -- getenv, *_NSGetEnviron() and the `environ` symbol,
// and eleven of the staged apps take one of them -- and all three used to hand
// over the launcher's, a name at a time or whole. On a phone that is the
// launcher's container and the handful of names dyld puts there; on the Mac,
// where the simulator runs, it is the person's login session. USER and LOGNAME
// are their account name, HOME is /Users/<them>, TMPDIR is a directory under
// /var/folders that belongs to that session, and every IOS32_* switch this
// emulator was started with is in there beside them.
//
// Two things are wrong with that, and the small one is the leak: the guest can
// read the person's name and the emulator's own settings.
//
// The large one is HOME. getenv("HOME") is how a C or C++ port of this era
// finds where it may write, and NSHomeDirectory() has answered with the guest's
// own container for a long time -- so the same app saved into its own folder
// when it asked in Objective-C and into the launcher's when it asked in C, and
// nothing connected the two halves.
//
// So it is built, and built to look like a process on a phone: the seven names
// an iOS app really has, with this guest's container in the three that name a
// directory. Anything else is absent, which is what it is on a device -- no
// environment is inherited into an app there, so a guest asking for a name it
// did not set itself gets the null it would get on the phone this was written
// for.
// See the header. The four spellings of "what is this process called", made
// one. getprogname is where it was found: a licence signed for the app's own
// process name is compared by its SDK against getprogname's answer, which was
// the launcher's `ios32` -- so the licence failed to validate, the engine threw
// as it woke, and the game stopped at its loading screen with nothing written
// anywhere to say why.
std::string ObjCBridge::guestProcessName() {
    NSBundle* mine = (NSBundle*)guestBundle();
    NSString* leaf =
        [[mine objectForInfoDictionaryKey:@"CFBundleExecutable"] description];
    // No bundle yet, or one without the key: the executable's own file name is
    // the same answer by another route.
    if (!leaf.length) leaf = [mine.executablePath lastPathComponent];
    if (!leaf.length) leaf = [NSProcessInfo.processInfo.processName copy];
    return leaf.length ? leaf.UTF8String : "ios32";
}

std::string ObjCBridge::guestExecutablePath() {
    // Under the bundle's short link, as -executablePath answers it: the
    // executable's parent's parent is then the guest's own home, as it is on a
    // phone, and _NSGetExecutablePath, argv[0] and the image names agree with
    // NSBundle about where the app is.
    NSString* mine = guestShortPath([(NSBundle*)guestBundle() executablePath]);
    if (mine.length) return mine.UTF8String;
    // No guest bundle: the harness, or a guest launched by path. The
    // launcher's own is then the only answer there is.
    char here[PATH_MAX + 1] = {};
    uint32_t room_for = sizeof here - 1;
    if (::_NSGetExecutablePath(here, &room_for) != 0) here[0] = 0;
    return here;
}

// See the header. The same rewrite, for a caller holding a C string.
std::string ObjCBridge::guestPathFor(const std::string& host_path) {
    if (guest_home_.empty() || host_path.empty()) return host_path;
    NSString* mapped = guestContainerPath(@(host_path.c_str()));
    return mapped.UTF8String ?: host_path;
}

// See the header. The links are few -- Documents, Library, tmp, the bundle and
// the home itself -- and the longest target is tried first, so a link inside
// another's target would still be answered by its own name.
std::string ObjCBridge::guestViewOfRealPath(const std::string& real) const {
    for (const auto& [target, link] : guest_links_) {
        if (real.compare(0, target.size(), target) == 0 &&
            (real.size() == target.size() || real[target.size()] == '/')) {
            return link + real.substr(target.size());
        }
    }
    return real;
}

std::vector<std::pair<std::string, std::string>> ObjCBridge::guestEnvironment() {
    NSString* home = guestContainerPath(NSHomeDirectory());
    NSString* tmp = guestContainerPath(NSTemporaryDirectory());
    return {
        // The path a device has, which is not a path anything can execute on
        // one: it is there because a shell-quoting library reads it and not
        // because anybody looks in those directories.
        {"PATH", "/usr/bin:/bin:/usr/sbin:/sbin"},
        {"HOME", home.UTF8String},
        // CoreFoundation's own name for the same directory. A guest linked
        // against the C API reads this one; NSHomeDirectory reads the other.
        {"CFFIXED_USER_HOME", home.UTF8String},
        {"TMPDIR", tmp.UTF8String},
        // Who an app runs as on a phone. See getpwuid_r in libc_bridge.mm,
        // which answers the same name for the same reason, and getuid, which
        // has answered mobile's 501 since long before either.
        {"USER", "mobile"},
        {"LOGNAME", "mobile"},
        {"SHELL", "/bin/sh"},
    };
}

#if TARGET_OS_IPHONE
// The question the guest cannot put for itself.
//
// +requestAccessForMediaType:completionHandler: answers on a queue of its own
// choosing, and the guest is a single register file driven from the main run
// loop -- there is nowhere for an answer to arrive into and no one to wait for
// it. Waiting is worse than useless besides: the dialog is presented on the
// main run loop, the same one the guest occupies, so blocking there blocks the
// very thing that would unblock it.
//
// So the question is put early and nothing is waited for. Early means the
// moment the guest binds AVCaptureDevice -- an app that names the class intends
// to capture, and it names it while it is still loading, long before the screen
// that needs an answer.
//
// Early is still not early enough for an AR tracker, which counts the cameras
// while the guest is loading too and never counts again; a host that has a
// launcher in front of it settles the question before the guest exists at all,
// and by the time the bind runs there is nothing here left to ask. What
// remains is the case with no launcher to do it, and the guest that reaches a
// camera without ever naming the class.
void ObjCBridge::askForCaptureAccess(NSString* media_type) {
    if (!media_type) return;
    if (!capture_access_asked_.insert(media_type.UTF8String).second) return;
    if ([AVCaptureDevice authorizationStatusForMediaType:media_type] !=
        AVAuthorizationStatusNotDetermined) {
        return;  // already settled; asking again shows nobody anything
    }
    [AVCaptureDevice requestAccessForMediaType:media_type
                             completionHandler:^(BOOL granted) {
                                 NSLog(@"ios32: %@ capture %@", media_type,
                                       granted ? @"granted" : @"refused");
                             }];
}

// The same question about where the person is, and it is put later on purpose.
//
// The camera's is asked at the bind because an AR tracker counts the cameras
// while it is still loading and never counts again. Nothing does that with a
// location: an app asks for one when a screen wants one, and that can be a
// button. So the honest moment here is the call itself -- which is also the
// only reading of "not at the emulator's first launch" that survives an app
// being merely *installed*.
//
// What the era did: -startUpdatingLocation raised the dialog. iOS 8 moved the
// asking to -requestWhenInUseAuthorization and left the start silent without
// it, which is not a refusal the guest can see. Measured on a guest:
// +locationServicesEnabled YES, +authorizationStatus NotDetermined, then
// alloc/init/setDelegate:/setDesiredAccuracy:/startUpdatingLocation, and two
// seconds later -locationManager:didFailWithError: -- the app's own error
// alert, every time.
//
// Reached through the runtime rather than through CoreLocation's headers,
// because this host does not link CoreLocation: it arrives on the guest's own
// bind (see loadImportLibrary), so an app that never wanted a location never
// brings it in and never pays for it.
void ObjCBridge::askForLocationAccess(id manager) {
    Class cls = objc_getClass("CLLocationManager");
    if (!manager || !cls) return;
    // Remembered whether or not the question is then put, because what this
    // list is for is the restart after a grant and the grant may be answering
    // a question an earlier manager asked. Only managers this session's guest
    // actually started go in it, and each is restarted at most once.
    //
    // Retained. A guest may allocate a fresh CLLocationManager every time a
    // button is pressed and store it in the same property, so the one before it
    // is released there and then -- and the authorisation callback that arrives
    // with the *new* manager would otherwise send -startUpdatingLocation to the
    // address the old one used to be at.
    if (std::find(location_started_.begin(), location_started_.end(),
                  (void*)manager) == location_started_.end()) {
        location_started_.push_back((void*)[manager retain]);
    }
    // +authorizationStatus is the class method every version has had. The
    // instance property that replaced it in iOS 14 answers the same number,
    // and the deployment target here is older than that.
    using StatusFn = int (*)(id, SEL);
    SEL status_sel = sel_registerName("authorizationStatus");
    if (![cls respondsToSelector:status_sel]) return;
    const int status = ((StatusFn)objc_msgSend)((id)cls, status_sel);
    // 0 is kCLAuthorizationStatusNotDetermined, and it is the only state worth
    // asking in: denied and restricted are settled -- only Settings moves them
    // -- and the two authorised values need nothing. Named by number because
    // the enumeration lives in a header this file does not include.
    if (status != 0) return;
    SEL ask = sel_registerName("requestWhenInUseAuthorization");
    if (![manager respondsToSelector:ask]) return;
    // When in use and not always: the guest runs while its screen is up and
    // this host stops it when it is not, so "always" would be asking for
    // something no guest here can spend.
    ((void (*)(id, SEL))objc_msgSend)(manager, ask);
    location_asked_ = true;
    NSLog(@"ios32: the guest started a location service with nobody asked yet; "
          @"asked for when-in-use on its behalf");
}

// The callback that was withdrawn, delivered out of the one that replaced it.
//
// -locationManager:didUpdateToLocation:fromLocation: was how a fix arrived in
// 2013. It was deprecated in iOS 6 and removed in iOS 10, and what replaced it
// -- -locationManager:didUpdateLocations: -- is a selector these apps have
// never heard of: a delegate that implements the old one and nothing else is
// asked by CoreLocation whether it responds to the new one, says no, and
// CoreLocation has nowhere to put the fix it has.
//
// Added to the delegate's own class rather than answered from a shim of ours,
// because the delegate is the guest's object and its -respondsToSelector: is
// what CoreLocation consults. Only where the guest has the old method and not
// the new one: a class that knows the modern callback is left alone entirely.
void ObjCBridge::teachLocationDelegate(id delegate) {
    if (!delegate) return;
    // Asked of the class without trusting the word to be an object: what
    // -setDelegate: was handed is the guest's, and object_getClass of a word
    // that is not one read a class out of nothing -- a location delegate took
    // the launcher down in class_respondsToSelector here.
    Class cls = (Class)const_cast<void*>(nativeClassOf(delegate));
    if (!cls) return;
    SEL now = sel_registerName("locationManager:didUpdateLocations:");
    SEL then = sel_registerName("locationManager:didUpdateToLocation:fromLocation:");
    if (!class_respondsToSelector(cls, then)) return;
    if (class_respondsToSelector(cls, now)) return;
    // The previous fix, which is the old callback's second argument and has no
    // modern equivalent -- the array carries only what is new. Held on the
    // delegate itself so it dies with it, and nil the first time, which is
    // exactly what the framework passed on the first update.
    static const void* kPrevious = &kPrevious;
    IMP deliver = imp_implementationWithBlock(^(id self, id manager, NSArray* locations) {
        id newest = locations.lastObject;
        if (!newest) return;
        id previous = objc_getAssociatedObject(self, kPrevious);
        objc_setAssociatedObject(self, kPrevious, newest,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(self, then, manager, newest,
                                                      previous);
    });
    if (!class_addMethod(cls, now, deliver, "v@:@@")) return;
    NSLog(@"ios32: %s hears only the withdrawn location callback; "
          @"-locationManager:didUpdateLocations: added to deliver it",
          class_getName(cls));

    // And the grant, which arrives after the start it was asked for. A start
    // made while the answer was undecided is refused with an error rather than
    // held, so the manager has to be told again once there is an answer --
    // otherwise the person taps Allow and nothing whatever happens, which is
    // the same silence they had before.
    //
    // On the modern callback, which iOS 14 prefers over the pair-taking one;
    // the old one is still forwarded below where a guest has it, because
    // adding this method is what stops CoreLocation from calling that.
    SEL changed = sel_registerName("locationManagerDidChangeAuthorization:");
    SEL changed_old = sel_registerName("locationManager:didChangeAuthorizationStatus:");
    if (class_respondsToSelector(cls, changed)) return;
    ObjCBridge* self_bridge = this;
    IMP settled = imp_implementationWithBlock(^(id self, id manager) {
        // The method stays on the class, and a synthesised class outlives the
        // session that made it -- so a callback arriving after the guest has
        // stopped must find nothing to do. See
        // ios32-a-category-outlives-the-session.
        if (self_bridge->shut_down_ || self_bridge->died_) return;
        Class mgr_cls = objc_getClass("CLLocationManager");
        SEL status_sel = sel_registerName("authorizationStatus");
        const int status = mgr_cls && [mgr_cls respondsToSelector:status_sel]
                               ? ((int (*)(id, SEL))objc_msgSend)((id)mgr_cls,
                                                                  status_sel)
                               : 0;
        // 3 is the authorisation an app of this era knew and 4 is when-in-use,
        // which is what this host asks for. Both are a yes.
        if (status == 3 || status == 4) self_bridge->restartLocationServices();
        if (class_respondsToSelector(object_getClass(self), changed_old)) {
            ((void (*)(id, SEL, id, int))objc_msgSend)(self, changed_old, manager,
                                                       status);
        }
    });
    class_addMethod(cls, changed, settled, "v@:@");
}

// Every manager the guest started, told again now that there is an answer.
//
// Once each: -startUpdatingLocation is idempotent, but the callback that
// brings us here can arrive more than once and a guest that has since stopped
// its manager should not be restarted behind its back.
void ObjCBridge::restartLocationServices() {
    if (location_started_.empty()) return;
    SEL start = sel_registerName("startUpdatingLocation");
    std::vector<void*> again;
    again.swap(location_started_);
    size_t started = 0;
    for (void* one : again) {
        id manager = (id)one;
        // A manager the guest has let go of is not one to start again: the
        // only reference left is the one taken above, and its delegate --
        // which CLLocationManager holds weakly -- may be gone with it. Started
        // anyway, it would deliver a fix to nobody, or to whatever now stands
        // where the delegate did.
        if (CFGetRetainCount((CFTypeRef)manager) > 1 &&
            [manager respondsToSelector:start]) {
            ((void (*)(id, SEL))objc_msgSend)(manager, start);
            ++started;
        }
        [manager release];
    }
    NSLog(@"ios32: location settled; %zu of %zu manager(s) the guest had "
          @"started were started again", started, again.size());
}
#endif

// Whether the guest asked for a class, spelled in two halves.
//
// The name is assembled rather than written down, because a literal here is a
// literal in the binary. The check that turned away UIWebView apps in 2020
// (ITMS-90809) scanned for the string as well as for the symbol, and after the
// substitutions below there is nowhere else either could come from -- this
// file is the last place the old names appear at all. Split so that neither
// half is the name, and readable for the same reason it is split: "UIWeb"
// "View" says what it matches without being it.
static bool wantsClass(const char* want, const char* head, const char* tail) {
    const size_t h = strlen(head);
    return strncmp(want, head, h) == 0 && strcmp(want + h, tail) == 0;
}

#if TARGET_OS_IPHONE
// The stand-in that a class of UIKit's gives back from its -initWithCoder:, for
// a nib that names the class as a view's custom one; nullptr for any other
// name. See registeredGuestClassName.
namespace {  // where encodings.mm declares it
static const char* standInDecodedInPlaceOf(const char* name) {
    if (wantsClass(name, "UIWeb", "View")) return "Ios32WebView";
    if (strcmp(name, "UISearchDisplayController") == 0) return "Ios32SearchDisplay";
    if (strcmp(name, "UISplitViewController") == 0 && Ios32SplitViewsAreTheEras())
        return "Ios32SplitViewController";
    return nullptr;
}
}  // namespace
#endif

bool ObjCBridge::loadImportLibrary(const std::string& leaf, const char* wanted) {
    if (leaf.empty()) return false;
    // Once per library, whatever the answer was. The bind records the install
    // name's last component, which is what dyld matches on and not something
    // dlopen can find, so every attempt is a guess at a path and there is no
    // point making the same guess twice.
    static std::map<std::string, bool> tried;
    auto seen = tried.find(leaf);
    if (seen != tried.end()) return seen->second;
    NSString* name = @(leaf.c_str());
    bool loaded = false;
    // A plain dylib is not a framework and is not under one. Swift is the case
    // that matters: an app of this era carries its own libswiftCore, whose
    // install name reduces to a leaf that no .framework path can be built
    // from, and the system's copy lives in /usr/lib/swift. Without this a Swift
    // app's SwiftObject is a class nothing can answer for.
    if ([name hasSuffix:@".dylib"]) {
        for (NSString* dir in @[ @"/usr/lib/swift", @"/usr/lib" ]) {
            NSString* path = [dir stringByAppendingPathComponent:name];
            if (dlopen(path.UTF8String, RTLD_LAZY)) {
                loaded = true;
                break;
            }
        }
    }
    // Both framework roots, because an app of this era links public and
    // private ones alike, and the loader is told to bring the image in without
    // binding anything else.
    for (NSString* root in @[ @"/System/Library/Frameworks",
                              @"/System/Library/PrivateFrameworks" ]) {
        if (loaded) break;
        NSString* path =
            [NSString stringWithFormat:@"%@/%@.framework/%@", root, name, name];
        if (dlopen(path.UTF8String, RTLD_LAZY)) {
            loaded = true;
            break;
        }
    }
    if (!loaded) {
        NSLog(@"ios32: %s wanted %s, which will not load", wanted, leaf.c_str());
    }
    tried[leaf] = loaded;
    return loaded;
}

// The class a guest asking for `want` should really be given.
//
// Two callers, and until now only one of them asked. The class *binds* went
// through this chain -- a guest naming _OBJC_CLASS_$_UIAlertView got
// Ios32AlertView -- while `objc_getClass("UIAlertView")` at run time got the
// real one, which still resolves and raises "UIAlertView is deprecated and
// unavailable" on the first message. An app that looks a class up by name gets
// the unsubstituted one, and so does an injected library, which has no binds
// of its own to rewrite: the first thing tried through mods/<id>/dylib got as
// far as -initWithTitle:message:... and raised there.
//
// Returns its argument when nothing applies, so a caller can use the answer
// unconditionally.
static const char* substitutedClassName(const char* want, bool metal) {
    if (!want) return want;
    if (metal) {
        if (strcmp(want, "EAGLContext") == 0) want = "Ios32MetalContext";
        else if (strcmp(want, "CAEAGLLayer") == 0) want = "CAMetalLayer";
        // A GLKit guest never names its own layer class -- GLKView's is inside
        // GLKit and answers CAEAGLLayer -- so the substitution above cannot
        // reach it. The view itself is substituted instead; see Ios32GLKView.
        else if (strcmp(want, "GLKView") == 0) want = "Ios32GLKView";
    } else if (strcmp(want, "EAGLContext") == 0) {
        // The framework's own renderer still gets a stand-in, for one
        // reason: an ES 1.1 context refuses every call the fixed-function
        // shim makes. See Ios32GLContext in gles_bridge.mm.
        want = "Ios32GLContext";
    }
    // GLKit's effect and its loader, whichever renderer answers: both still
    // resolve, and both do their work in the host's OpenGL ES, where a guest's
    // context is not -- and the effect's matrices are unions no send can
    // carry. See Ios32GLKBaseEffect.
    if (strcmp(want, "GLKBaseEffect") == 0) want = "Ios32GLKBaseEffect";
    else if (strcmp(want, "GLKTextureLoader") == 0) want = "Ios32GLKTextureLoader";
    // UIAlertView is still a class the runtime will hand over, and every
    // message to it raises for a scene-based app. The stand-in is the
    // guest's only way to say anything at all when a request fails.
    if (wantsClass(want, "UIAlert", "View")) want = "Ios32AlertView";
    // And its other half, on the same terms. Two of the staged apps raise one;
    // see Ios32ActionSheet.
    if (wantsClass(want, "UIAction", "Sheet")) want = "Ios32ActionSheet";
    // Both Game Center screens still exist and still present; what they
    // put on screen is another process's, and it will not open for a
    // bundle that is not the one the scores are registered to. The
    // launcher can never be that bundle -- see Ios32GameCenterViewController
    // -- and a standalone app is, so there the system's own are left.
    if (!processIsTheGuest() && (strcmp(want, "GKLeaderboardViewController") == 0 ||
                                 strcmp(want, "GKAchievementViewController") == 0)) {
        want = "Ios32GameCenterViewController";
    }
    // The era's two posting screens, on the same terms and for the same
    // reason: both classes still resolve, and the account either of them
    // would post through has not existed since iOS 11. Unconditional
    // because no host can bring that account back -- see
    // Ios32ShareViewController.
    if (strcmp(want, "TWTweetComposeViewController") == 0 ||
        strcmp(want, "SLComposeViewController") == 0) {
        want = "Ios32ShareViewController";
    }
    // The era's film player, which still resolves and whose -view is a proxy
    // with nothing behind it. Unconditional for the same reason: no host puts
    // the implementation back -- see Ios32MoviePlayer, which is the same class
    // rebuilt on AVPlayer. Compared exactly rather than by head and tail,
    // because MPMoviePlayerViewController is a different class that is
    // answered by a stand-in of its own, just below.
    if (strcmp(want, "MPMoviePlayerController") == 0) {
        want = "Ios32MoviePlayer";
    }
    // And the controller around it, whose view is the same empty proxy --
    // see Ios32MoviePlayerViewController.
    if (strcmp(want, "MPMoviePlayerViewController") == 0) {
        want = "Ios32MoviePlayerViewController";
    }
    // Foundation's private class names of the guest's day that are gone now.
    // Code of the era wrote [[obj class] description] into its own archives
    // and read it back with NSClassFromString -- a guest's decoder can,
    // over files shipped in its bundle -- and on iOS 27 NSCFString,
    // NSCFNumber, NSCFBoolean, NSCFSet, NSCFDate and NSCFConstantString resolve
    // to nothing (NSCFDictionary, NSCFArray and NSCFData still do). Each is
    // answered with the class that took its place, so a category method on
    // NSString or NSNumber is still found through it. Measured on the
    // simulator; the rest were left alone because they are still there.
    {
        static const struct { const char* was; const char* now; } kGone[] = {
            {"NSCFString", "__NSCFString"},
            {"NSCFConstantString", "__NSCFConstantString"},
            {"NSCFNumber", "__NSCFNumber"},
            {"NSCFBoolean", "__NSCFBoolean"},
            {"NSCFSet", "__NSCFSet"},
            {"NSCFDate", "__NSDate"},
        };
        if (want[0] == 'N' && want[1] == 'S' && want[2] == 'C' && want[3] == 'F') {
            for (const auto& g : kGone) {
                if (strcmp(want, g.was) == 0) {
                    want = g.now;
                    break;
                }
            }
        }
    }
    // A store of the person's, which the system answers for where the process is
    // the guest's own. The launcher's answers to each are below.
    if (const char* own = systemsStore(want)) return own;
    // The music library and its queries, which TCC ends the process for --
    // see Ios32MediaLibrary. The launcher deliberately does not carry the usage
    // string that would let them through.
    if (strcmp(want, "MPMediaLibrary") == 0) want = "Ios32MediaLibrary";
    if (strcmp(want, "MPMediaQuery") == 0) want = "Ios32MediaQuery";
    // And the picker over that library, which on top of it is the phone's and
    // not the iPad's -- see Ios32MediaPickerController.
    if (strcmp(want, "MPMediaPickerController") == 0) want = "Ios32MediaPickerController";
    // And the photo library, for the same reason -- see Ios32AssetsLibrary.
    if (strcmp(want, "ALAssetsLibrary") == 0) want = "Ios32AssetsLibrary";
    // And every other store the launcher carries no usage string for, and the
    // motion coprocessor an iPhone 5 did not have -- see standins_privacy.mm.
    // On every host: nothing in them needs UIKit, so the harness answers a
    // guest's send the way the phone's launcher does.
    {
        static const struct { const char* was; const char* now; } kRefused[] = {
            {"PHPhotoLibrary", "Ios32PhotoLibrary"},
            {"PHFetchResult", "Ios32PhotoFetchResult"},
            {"PHAsset", "Ios32PhotoAsset"},
            {"PHCollection", "Ios32PhotoCollection"},
            {"PHAssetCollection", "Ios32PhotoAssetCollection"},
            {"PHCollectionList", "Ios32PhotoCollectionList"},
            {"PHImageManager", "Ios32PhotoImageManager"},
            {"PHCachingImageManager", "Ios32PhotoCachingImageManager"},
            {"CNContactStore", "Ios32ContactStore"},
            {"EKEventStore", "Ios32EventStore"},
            {"CMMotionActivityManager", "Ios32MotionActivityManager"},
            {"CMStepCounter", "Ios32StepCounter"},
            {"CMPedometer", "Ios32Pedometer"},
            {"CMAltimeter", "Ios32Altimeter"},
            {"SFSpeechRecognizer", "Ios32SpeechRecognizer"},
            {"INPreferences", "Ios32SiriPreferences"},
            {"SKCloudServiceController", "Ios32CloudServiceController"},
            {"HMHomeManager", "Ios32HomeManager"},
        };
        for (const auto& r : kRefused) {
            if (want[0] == r.was[0] && want[1] == r.was[1] && strcmp(want, r.was) == 0) {
                want = r.now;
                break;
            }
        }
    }
    // The iPad's popover, which raises on the phone under the guest. See
    // Ios32PopoverController.
    if (strcmp(want, "UIPopoverController") == 0) want = "Ios32PopoverController";
#if TARGET_OS_IPHONE
    // And its split view, for an app of before iOS 8. See Ios32SplitViewController.
    if (strcmp(want, "UISplitViewController") == 0 && Ios32SplitViewsAreTheEras()) {
        want = "Ios32SplitViewController";
    }
#endif
    // The era's search screen, which still resolves and raises the moment it
    // is asked to decode. Unconditional for the same reason -- see
    // Ios32SearchDisplay, which is the same class rebuilt. A guest that builds
    // one in code gets it here; one that has it in a nib gets it through the
    // -initWithCoder: below, which is the path this was found on.
    if (strcmp(want, "UISearchDisplayController") == 0) {
        want = "Ios32SearchDisplay";
    }
    // The era's text view, which scrolled under a drag because there was
    // nothing else for a drag to mean. See Ios32TextView.
    if (strcmp(want, "UITextView") == 0) {
        want = "Ios32TextView";
    }
    // The era's web view, which still resolves and still deadlocks the
    // process the first time a page it is showing touches localStorage.
    // Unconditional for the same reason as the two above: no host brings
    // back a WebKitLegacy that does not do this -- see Ios32WebView, which
    // is the same class rebuilt on WKWebView.
    if (wantsClass(want, "UIWeb", "View")) {
        want = "Ios32WebView";
    }
    // The preferences, which Foundation would keep in the launcher's own
    // domain -- one plist for every app that ever ran here, in a directory
    // nobody can open. See Ios32UserDefaults.
    //
    // Conditional, unlike the substitutions above: what it substitutes is
    // a place to write, and when there is no place -- the macOS harness,
    // or a container that could not be made -- the guest is better off
    // with Foundation's shared domain than with a store that forgets
    // everything when the process ends.
    if (strcmp(want, "NSUserDefaults") == 0 && Ios32GuestPreferencesAvailable()) {
        want = "Ios32UserDefaults";
    }
    // The iCloud key-value store, which for a process with no entitlement
    // keeps nothing and answers nil for the whole of itself. With no container
    // the stand-in is a store in memory, which is still more than the guest was
    // getting. See Ios32UbiquitousKeyValueStore. A standalone app whose
    // signature has the app's own identifier for one has iCloud's.
    if (strcmp(want, "NSUbiquitousKeyValueStore") == 0 && !iCloudKeepsAStore()) {
        want = "Ios32UbiquitousKeyValueStore";
    }
    // Who the guest is, which Foundation would answer with who the launcher
    // is. Unconditional: there is no state this needs and nothing to fall back
    // to -- the name, the host name, the environment and the arguments are
    // wrong in every session, harness included. See Ios32ProcessInfo.
    if (strcmp(want, "NSProcessInfo") == 0) {
        want = "Ios32ProcessInfo";
    }
    return want;
}

namespace {

// The legacy store's dialogues, which are itunesstored's and not the
// launcher's: put up over SpringBoard, they queue, outlive the app that raised
// them and hold the launcher out of the foreground until each is answered --
// which in a crawl is never. Each patch is made once its class exists rather
// than once per process: iTunesStoreUI and iTunesStore are loaded only for the
// guests whose frameworks link them, and some load them after the guest's
// classes are bound, when an alert still arrives with the patch never made. So
// this is asked again whenever an image is added; see installQuietStoreKit's
// neighbour below, which arranges that.
//
// None of the classes or selectors patched here is in the SDK, and no
// published call keeps itunesstored from putting its dialogues up. The bind's
// substitutions (substitutedClassName) are no way round it: the store's
// frameworks a guest links are the host's own, loaded from
// /System/Library/PrivateFrameworks by loadImportLibrary, and the dialog --
// and the requests, wherever those frameworks make them -- come out of their
// code, whose references to the classes dyld binds and the bridge never sees.
// A stand-in bound in place of a class would answer only the guest's own
// sends. Not loading the frameworks at all would make the guest's references
// to them nil, which is less than it has now: its store pages are made by
// them, and fail only once they load.
void quietTheStore() {
    // The store's refusal, kept off SpringBoard.
    //
    // iTunesStoreUI renders a store page that is a web page only where its
    // bag allows legacy web views, and on iOS 27 it never does: the page
    // fails with SSErrorDomain 111, "Legacy web view not allowed", and the
    // error becomes an ISDialog -- through -[SUViewController
    // presentDialogForError:pendUntilVisible:], SUDialogManager, the client
    // interface -- which itunesstored puts up as a system alert over
    // everything. A guest that fetches its store at launch, or on a store tab,
    // raises one each time, and the alerts queue up and hold the launcher out
    // of the foreground until somebody answers each -- which in a crawl is
    // never, and they outlive the app that raised them. The page fails either
    // way; only that dialog is not made. Patched once the class exists rather
    // than once per process: iTunesStore is loaded only for the guests whose
    // frameworks link it.
    static std::atomic<bool> store_dialog_patched{false};
    if (!store_dialog_patched.load(std::memory_order_acquire)) {
        Class dialog = objc_getClass("ISDialog");
        SEL make = sel_registerName("initWithError:");
        Method m = dialog ? class_getInstanceMethod(dialog, make) : nullptr;
        if (m && !store_dialog_patched.exchange(true, std::memory_order_acq_rel)) {
            using Init = id (*)(id, SEL, NSError*);
            Init was = (Init)method_getImplementation(m);
            IMP quiet = imp_implementationWithBlock(^id(id self, NSError* error) {
                if (error.code == 111 && [error.domain isEqualToString:@"SSErrorDomain"]) {
                    NSLog(@"ios32: the store's \"%@\" is not put up as a system alert",
                          error.localizedDescription);
                    [self release];
                    return nil;
                }
                return was(self, make, error);
            });
            method_setImplementation(m, quiet);
        }
    }
    // And the store's question that wants an account. Some guests
    // ask StoreServices whether there is an update to themselves --
    // -[SSSoftwareUpdatesRequest startWithUpdatesResponseBlock:], forced -- and
    // itunesstored answers by putting up its own サインイン sheet, which stays in
    // front of the launcher as long as the alert above. A guest the launcher
    // runs was not installed from the store and has no update there to find, so
    // the answer is the one a store with nothing new gives: no updates, no
    // error, and the daemon never asked.
    static std::atomic<bool> updates_patched{false};
    if (!updates_patched.load(std::memory_order_acquire)) {
        Class req = objc_getClass("SSSoftwareUpdatesRequest");
        SEL start = sel_registerName("startWithUpdatesResponseBlock:");
        Method m = req ? class_getInstanceMethod(req, start) : nullptr;
        if (m && !updates_patched.exchange(true, std::memory_order_acq_rel)) {
            IMP none = imp_implementationWithBlock(^(id self, void (^done)(NSArray*, NSError*)) {
                NSLog(@"ios32: the store is not asked for updates to the guest");
                if (!done) return;
                void (^copied)(NSArray*, NSError*) = [done copy];
                dispatch_async(dispatch_get_main_queue(), ^{
                    copied(@[], nil);
                    [copied release];
                });
            });
            method_setImplementation(m, none);
        }
    }
    // And the store's sign-in itself. An SSAuthenticateRequest is the
    // client asking itunesstored to put up its サインイン sheet: a guest's directory
    // requests do it behind the update check above, and the sheet queues on
    // SpringBoard with the alerts. The legacy store these apps talk to has no
    // account to give them, and nobody signs in on the launcher's behalf, so
    // the request ends the way a person's Cancel ends it -- with an error, and
    // the daemon never asked.
    static std::atomic<bool> auth_patched{false};
    if (!auth_patched.load(std::memory_order_acquire)) {
        Class req = objc_getClass("SSAuthenticateRequest");
        Method with_block = req ? class_getInstanceMethod(
                                      req, sel_registerName("startWithAuthenticateResponseBlock:"))
                                : nullptr;
        Method plain = req ? class_getInstanceMethod(req, @selector(start)) : nullptr;
        if (with_block && !auth_patched.exchange(true, std::memory_order_acq_rel)) {
            NSError* (^cancelled)(void) = [^NSError*(void) {
                return [NSError errorWithDomain:@"SSErrorDomain"
                                           code:16
                                       userInfo:@{NSLocalizedDescriptionKey:
                                                      @"The sign-in was cancelled"}];
            } copy];
            method_setImplementation(with_block, imp_implementationWithBlock(
                ^(id self, void (^done)(id, NSError*)) {
                    NSLog(@"ios32: the store is not asked to sign in");
                    if (!done) return;
                    void (^copied)(id, NSError*) = [done copy];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        copied(nil, cancelled());
                        [copied release];
                    });
                }));
            if (plain) {
                method_setImplementation(plain, imp_implementationWithBlock(^(id self) {
                    NSLog(@"ios32: the store is not asked to sign in");
                    [self retain];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        id delegate = [self respondsToSelector:@selector(delegate)]
                                          ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(delegate))
                                          : nil;
                        SEL failed = sel_registerName("request:didFailWithError:");
                        if ([delegate respondsToSelector:failed]) {
                            ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, failed, self,
                                                                      cancelled());
                        }
                        [self release];
                    });
                }));
            }
        }
    }
}

// quietTheStore, asked again after every image dyld adds. On the main queue
// rather than in the callback: dyld holds its lock there and the image's
// classes may not have been realised yet.
void quietTheStoreAsImagesArrive() {
    static std::once_flag once;
    std::call_once(once, [] {
        _dyld_register_func_for_add_image([](const struct mach_header*, intptr_t) {
            dispatch_async(dispatch_get_main_queue(), ^{ quietTheStore(); });
        });
    });
}

// StoreKit answered here rather than by the system.
//
// A guest's purchases were never going to work: its products are registered
// to its own bundle identifier, in a store that has long stopped selling most
// of them, and the launcher has none. What asking the real StoreKit did was
// bring up the system's "Apple Account にサインイン" on a simulator with no
// account. An -[SKProductsRequest start] at launch did it, and so did a store
// SDK; the dialogue then stayed in front of the launcher until a person
// answered it, and a crawl stopped there.
// (A standalone app is the app the store sold; see letTheStoreThrough.)
// So, without the system, as a device with In-App Purchases turned off:
//   - payments are not allowed, which is the answer most of these apps check
//     first and hide their store on -- unless the launcher's "In-App Purchases"
//     switch says they are, for the apps that never asked and stop when the
//     store they took for granted is not there (see ios32PaymentsAllowed);
//   - a products request finds a stand-in for each product asked for, and a
//     payment for one fails as not allowed;
//   - a receipt request fails, as it does when the store cannot be reached;
//   - a restore fails as if it had been cancelled;
//   - transaction observers are kept here, and nothing is ever queued.
void installQuietStoreKit() {
    static bool done = false;
    if (done) return;
    Class queue = objc_getClass("SKPaymentQueue");
    Class request = objc_getClass("SKRequest");
    // Loaded here when nothing has yet: the launcher does not link StoreKit,
    // and the guest's own binding may not have reached it by now.
    if (!queue || !request) {
        dlopen("/System/Library/Frameworks/StoreKit.framework/StoreKit", RTLD_LAZY);
        queue = objc_getClass("SKPaymentQueue");
        request = objc_getClass("SKRequest");
    }
    if (!queue || !request) return;
    done = true;
    if (processIsTheGuest()) {
        letTheStoreThrough(queue);
        return;
    }
    static NSHashTable* observers = [[NSHashTable weakObjectsHashTable] retain];
    // Counted, so the line below says what was done rather than what was meant:
    // a selector this SDK has dropped is skipped without a word otherwise.
    int replaced = 0, asked = 0;
    auto replace = [&](Class cls, SEL sel, bool meta, id block) {
        ++asked;
        Method m = meta ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
        if (m) {
            method_setImplementation(m, imp_implementationWithBlock(block));
            ++replaced;
        }
    };
    // Asked each time rather than at install, which is once a process: the
    // switch is read again at every launch.
    replace(queue, @selector(canMakePayments), true,
            ^BOOL(id) { return ios32PaymentsAllowed() ? YES : NO; });
    // Both from the guest's own send, so each in a pool of its own: the weak
    // table reads the observers it already names as it adds one or takes one
    // off -- the one taken off as well -- a retain and an autorelease each,
    // which in the guest's pool held an observer past its owners. See
    // g_ios32LiveWebViews. The deliveries below read it on a turn of the main
    // queue, in the run loop's pool, and hold each observer across its call.
    replace(queue, @selector(addTransactionObserver:), false, ^(id, id observer) {
        if (!observer) return;
        @autoreleasepool {
            [observers addObject:observer];
        }
    });
    replace(queue, @selector(removeTransactionObserver:), false, ^(id, id observer) {
        if (!observer) return;
        @autoreleasepool {
            [observers removeObject:observer];
        }
    });
    replace(queue, @selector(transactions), false, ^NSArray*(id) {
        @synchronized(unfinishedTransactions()) {
            return [[unfinishedTransactions() copy] autorelease];
        }
    });
    // A purchase fails, as one does on a device with In-App Purchases turned
    // off, its error SKErrorPaymentNotAllowed; see failThePayment.
    //
    // With payments allowed it fails all the same, since there is no store to
    // take the money, and its error is the one a reachable device gave when
    // the store could not be reached: SKErrorUnknown, "Cannot connect to
    // iTunes Store". Not allowed would contradict what +canMakePayments has
    // just said, and the cancellation the restore below answers with is what
    // a person does, which nobody here did.
    replace(queue, @selector(addPayment:), false, ^(id self, id payment) {
        const bool allowed = ios32PaymentsAllowed();
        NSLog(allowed ? @"ios32: a guest asked to buy something; there is no store to reach, so the "
                        @"purchase fails"
                      : @"ios32: a guest asked to buy something; payments are not allowed here, so "
                        @"the purchase fails");
        failThePayment(self, payment, allowed ? 0 /* SKErrorUnknown */ : 4 /* SKErrorPaymentNotAllowed */,
                       allowed ? @"Cannot connect to iTunes Store"
                               : @"In-App Purchases are not allowed on this device.",
                       ^{ return observers.allObjects; });
    });
    replace(queue, @selector(finishTransaction:), false,
            ^(id, id transaction) { finishedTransaction(transaction); });
    id restore = ^(id self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError* cancelled = [NSError errorWithDomain:@"SKErrorDomain" code:2  // SKErrorPaymentCancelled
                                                 userInfo:nil];
            SEL failed = @selector(paymentQueue:restoreCompletedTransactionsFailedWithError:);
            for (id o in observers.allObjects) {
                if ([o respondsToSelector:failed])
                    ((void (*)(id, SEL, id, id))objc_msgSend)(o, failed, self, cancelled);
            }
        });
    };
    replace(queue, @selector(restoreCompletedTransactions), false, restore);
    replace(queue, sel_registerName("restoreCompletedTransactionsWithApplicationUsername:"), false,
            ^(id self, id) { ((void (^)(id))restore)(self); });
    // -start is SKRequest's; a subclass that overrides it is replaced as well.
    //
    // A products request is answered as a device with In-App Purchases turned
    // off answers one: the products come back, then -requestDidFinish:, and
    // paying for one fails (-addPayment: above). The store's own titles and
    // prices are not to be had, so each identifier asked for gets a stand-in
    // whose title is the identifier and whose price is zero.
    // No products at all, the store's answer for products it does not sell, is
    // a state a shop of the era never met while its products were on sale, and
    // one that buys only when its product came back sat on its own "connecting"
    // notice for good: the payment whose failure would have taken the notice
    // down was never made. Failing the request was worse: a guest's
    // -request:didFailWithError: can send a method of its own request class to
    // whatever request failed, and an SKProductsRequest has none.
    //
    // A request is told its identifiers only by -initWithProductIdentifiers:,
    // so they are kept on the request there.
    static const char kAskedFor = 0;
    if (Class products_request = objc_getClass("SKProductsRequest")) {
        SEL init_sel = @selector(initWithProductIdentifiers:);
        if (Method m = class_getInstanceMethod(products_request, init_sel)) {
            IMP original = method_getImplementation(m);
            replace(products_request, init_sel, false, ^id(id self, id identifiers) {
                id me = ((id (*)(id, SEL, id))original)(self, init_sel, identifiers);
                NSSet* asked_for = [identifiers isKindOfClass:[NSSet class]] ? identifiers
                                   : [identifiers isKindOfClass:[NSArray class]]
                                       ? [NSSet setWithArray:identifiers]
                                       : nil;
                if (me && asked_for) {
                    objc_setAssociatedObject(me, &kAskedFor, [[asked_for copy] autorelease],
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                return me;
            });
        }
    }
    // A subclass of the real SKProduct, so a guest testing the class or making
    // an SKPayment from it gets what it would have; it answers every property
    // an app of the era reads. -[SKPayment paymentWithProduct:] asks it for its
    // identifier.
    static Class stand_in_product = [] {
        Class base = objc_getClass("SKProduct");
        if (!base) return (Class)nil;
        Class c = objc_allocateClassPair(base, "Ios32StandInProduct", 0);
        if (!c) return objc_getClass("Ios32StandInProduct");
        class_addIvar(c, "ios32_identifier", sizeof(id), alignof(id), "@");
        objc_registerClassPair(c);
        Ivar held = class_getInstanceVariable(c, "ios32_identifier");
        auto add = [c](SEL sel, id block, const char* types) {
            class_addMethod(c, sel, imp_implementationWithBlock(block), types);
        };
        for (SEL named : {@selector(productIdentifier), @selector(localizedTitle)}) {
            add(named, ^NSString*(id me) { return object_getIvar(me, held); }, "@16@0:8");
        }
        add(@selector(localizedDescription), ^NSString*(id) { return @""; }, "@16@0:8");
        add(@selector(price), ^NSDecimalNumber*(id) { return [NSDecimalNumber zero]; },
            "@16@0:8");
        add(@selector(priceLocale), ^NSLocale*(id) { return [NSLocale currentLocale]; },
            "@16@0:8");
        for (const char* name : {"isDownloadable", "downloadable", "isFamilyShareable"}) {
            add(sel_registerName(name), ^BOOL(id) { return NO; }, "B16@0:8");
        }
        for (const char* name : {"downloadContentLengths", "contentLengths"}) {
            add(sel_registerName(name), ^NSArray*(id) { return @[]; }, "@16@0:8");
        }
        for (const char* name : {"downloadContentVersion", "contentVersion"}) {
            add(sel_registerName(name), ^NSString*(id) { return @""; }, "@16@0:8");
        }
        add(@selector(dealloc), ^(id me) {
            [object_getIvar(me, held) release];
            struct objc_super up = {me, class_getSuperclass(c)};
            ((void (*)(struct objc_super*, SEL))objc_msgSendSuper)(&up, @selector(dealloc));
        }, "v16@0:8");
        return c;
    }();
    static Class products_response = [] {
        Class base = objc_getClass("SKProductsResponse");
        if (!base) return (Class)nil;
        Class c = objc_allocateClassPair(base, "Ios32ProductsResponse", 0);
        if (!c) return objc_getClass("Ios32ProductsResponse");
        class_addIvar(c, "ios32_products", sizeof(id), alignof(id), "@");
        objc_registerClassPair(c);
        Ivar held = class_getInstanceVariable(c, "ios32_products");
        class_addMethod(c, @selector(products), imp_implementationWithBlock(^NSArray*(id me) {
                            NSArray* products = object_getIvar(me, held);
                            return products ? products : @[];
                        }),
                        "@16@0:8");
        class_addMethod(c, @selector(invalidProductIdentifiers),
                        imp_implementationWithBlock(^NSArray*(id) { return @[]; }), "@16@0:8");
        class_addMethod(c, @selector(dealloc), imp_implementationWithBlock(^(id me) {
                            [object_getIvar(me, held) release];
                            struct objc_super up = {me, class_getSuperclass(c)};
                            ((void (*)(struct objc_super*, SEL))objc_msgSendSuper)(
                                &up, @selector(dealloc));
                        }),
                        "v16@0:8");
        return c;
    }();
    id start = ^(id self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            id delegate = [self respondsToSelector:@selector(delegate)]
                              ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(delegate))
                              : nil;
            SEL received = @selector(productsRequest:didReceiveResponse:);
            Class products_request = objc_getClass("SKProductsRequest");
            if (products_response && products_request && [self isKindOfClass:products_request] &&
                [delegate respondsToSelector:received]) {
                NSMutableArray* products = [NSMutableArray array];
                NSSet* asked_for = objc_getAssociatedObject(self, &kAskedFor);
                Ivar named = stand_in_product
                                 ? class_getInstanceVariable(stand_in_product, "ios32_identifier")
                                 : nullptr;
                // A set has no order; the identifiers' own is the same from one
                // launch to the next.
                NSMutableArray* names = [NSMutableArray array];
                for (id identifier in named ? asked_for : nil) {
                    if ([identifier isKindOfClass:[NSString class]]) [names addObject:identifier];
                }
                [names sortUsingSelector:@selector(compare:)];
                for (NSString* identifier in names) {
                    id product = [[[stand_in_product alloc] init] autorelease];
                    object_setIvar(product, named, [identifier copy]);
                    [products addObject:product];
                }
                NSLog(@"ios32: a products request for %lu product(s) is answered with stand-ins "
                      @"(title the identifier, price 0); paying for one fails as not allowed",
                      (unsigned long)products.count);
                id response = [[[products_response alloc] init] autorelease];
                object_setIvar(response, class_getInstanceVariable(products_response, "ios32_products"),
                               [products copy]);
                ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, received, self, response);
                if ([delegate respondsToSelector:@selector(requestDidFinish:)])
                    ((void (*)(id, SEL, id))objc_msgSend)(delegate, @selector(requestDidFinish:),
                                                          self);
                return;
            }
            SEL failed = @selector(request:didFailWithError:);
            if ([delegate respondsToSelector:failed]) {
                NSError* offline = [NSError errorWithDomain:@"SKErrorDomain" code:0  // SKErrorUnknown
                                                   userInfo:@{NSLocalizedDescriptionKey:
                                                                  @"Cannot connect to iTunes Store"}];
                ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, failed, self, offline);
            }
        });
    };
    for (const char* name : {"SKRequest", "SKProductsRequest", "SKReceiptRefreshRequest"}) {
        if (Class c = objc_getClass(name)) replace(c, @selector(start), false, start);
    }
    NSLog(@"ios32: StoreKit is answered here (%d of %d methods replaced): no payments, no "
          @"requests reach the system",
          replaced, asked);
}
