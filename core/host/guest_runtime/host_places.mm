// Part of core/host/guest_runtime.mm: which of its two shapes this host is in, and where it keeps its own files in each.
// The launcher, which lists the apps a person put in its Documents, or a
// standalone app: a bundle that carries one app inside itself and is that app
// to the system -- its identifier, its name, its icon and its container.
//
//   X.app/Guest/X.app    the app as it was shipped, nothing in it changed
//
// The directory is the whole of the question. What makes such a bundle is
// tweak/standalone, for the add-on's installer (docs/standalone.md), and a
// launcher never has one.

// The directory the carried app is in, or nil in the launcher.
NSString* standaloneAppsRoot() {
    static NSString* const root = []() -> NSString* {
        NSString* dir =
            [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Guest"];
        for (NSString* name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir
                                                                                 error:nil]) {
            if ([name.pathExtension isEqualToString:@"app"]) return [dir copy];
        }
        return nil;
    }();
    return root;
}

// Where this host's own files go: converted images, mods, the log.
//
// The launcher's Documents, which the Files app and USB can reach. In a
// standalone app Documents is the app's own, as it was on the device the app
// was made for -- file sharing shows it, and the app lists it -- so the host's
// files are in a directory of their own in Library, and the app's saves are
// where a backup of the app has them.
NSString* hostStore() {
    static NSString* const own = []() -> NSString* {
        if (!standaloneAppsRoot()) return nil;
        NSString* dir =
            [NSHomeDirectory() stringByAppendingPathComponent:@(ObjCBridge::kStandaloneStore)];
        // Made here, since the log is opened in it before anything else is.
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        return [dir copy];
    }();
    if (own) return own;
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];
}

// Where the logs of the runs before this one go; see openLogFile.
NSString* logAttic() {
    NSString* library =
        standaloneAppsRoot()
            ? hostStore()
            : NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES)[0];
    return [library stringByAppendingPathComponent:@"logs"];
}

// Where a guest's Documents and Library are.
NSString* guestDataDirectory(NSString* identifier) {
    if (standaloneAppsRoot()) return NSHomeDirectory();
    return [[hostStore() stringByAppendingPathComponent:@"data"]
        stringByAppendingPathComponent:identifier];
}
