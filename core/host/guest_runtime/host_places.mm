// Part of core/host/guest_runtime.mm: which of its two shapes this host is in, and where it keeps its own files in each.
// The launcher, which lists the apps a person put in its Documents, or a
// standalone app: a bundle beside one app, which is that app to the system --
// its identifier, its name, its icon and its container.
//
//   X.app/                the app as it was shipped, nothing in it changed
//   PurpleAddon/X.app/    the bundle this process was started from
//
// The directory's name is the whole of the question. What makes such a bundle
// is tweak/standalone, for the add-on's installer (docs/standalone.md), and a
// launcher is never in one. An app that is not there, or cannot be read, does
// not make its bundle a launcher.

// The directory the one app is in, or nil in the launcher.
NSString* standaloneAppsRoot() {
    static NSString* const root = []() -> NSString* {
        NSString* beside = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent;
        if (![beside.lastPathComponent isEqualToString:@"PurpleAddon"]) return nil;
        return [beside.stringByDeletingLastPathComponent copy];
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
