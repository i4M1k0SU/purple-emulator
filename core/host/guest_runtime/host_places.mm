// Part of core/host/guest_runtime.mm: which of its two shapes this host is in, and where it keeps its own files in each.
// The launcher, which lists the apps a person put in its Documents, or a
// standalone app: a bundle made of one app, which is that app to the system --
// its identifier, its name, its icon and its container. The app itself is
// elsewhere, where the system installed it, with nothing in it changed.
//
// That the bundle says where is the whole of the question. What makes such a
// bundle is tweak/standalone, for the add-on's installer (docs/standalone.md),
// and a launcher never says it. An app that is not there, or cannot be read,
// does not make its bundle a launcher.

// The directory the one app is in, or nil in the launcher.
NSString* standaloneAppsRoot() {
    static NSString* const root = []() -> NSString* {
        NSString* app = [NSBundle.mainBundle objectForInfoDictionaryKey:@"PurpleAddonApp"];
        if (![app isKindOfClass:NSString.class]) return nil;
        return [app.stringByDeletingLastPathComponent copy];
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

// The system's keychain, for the bridge to give the guest; null where the guest
// has the bridge's own store.
//
// A standalone app has it: its process is the app, by an identifier and groups
// that tweak/standalone puts in the signature. In the launcher it would be one
// keychain for every guest. A signature that has neither is refused every call,
// so one is made for an item nobody has, and the store is there for it.
const ObjCBridge::Keychain* systemKeychain() {
    if (!standaloneAppsRoot()) return nullptr;
    NSDictionary* nothing = @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : @"jp.i4m1k0su.ios32.no-such-item",
    };
    if (SecItemCopyMatching((__bridge CFDictionaryRef)nothing, nullptr) ==
        errSecMissingEntitlement) {
        logf("ios32: this process may not use the system's keychain; the guest has a store "
             "of its own");
        return nullptr;
    }
    static const ObjCBridge::Keychain system = {
        [](const void* query, const void** result) -> int32_t {
            return SecItemCopyMatching(static_cast<CFDictionaryRef>(query), result);
        },
        [](const void* attributes, const void** result) -> int32_t {
            return SecItemAdd(static_cast<CFDictionaryRef>(attributes), result);
        },
        [](const void* query, const void* changes) -> int32_t {
            return SecItemUpdate(static_cast<CFDictionaryRef>(query),
                                 static_cast<CFDictionaryRef>(changes));
        },
        [](const void* query) -> int32_t {
            return SecItemDelete(static_cast<CFDictionaryRef>(query));
        },
    };
    return &system;
}
