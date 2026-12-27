// Part of core/src/bridge/objc_bridge.mm: the person's stores that the system answers for, where the process is the guest's own.
//
// The launcher refuses the photo library, the music library, the contacts and
// the calendars (standins_privacy.mm, standins_small_views.mm): the question
// would be put in its name, to every person, for every app it runs. A standalone
// app is the app to the system, which asks in its name, once, and keeps the
// answer with those of every other app in Settings. So there the guest has the
// frameworks themselves -- where the bundle has words to ask in, without which
// iOS ends the process, and where the system still has the class.
//
// What an iPhone 5 did not have, and what asks for more than words, stay the
// stand-ins': the motion coprocessor, speech, Siri and the homes.

#if TARGET_OS_IPHONE
// An app from before iOS 6 read the calendars without asking, since there was
// nothing to ask. iOS 6 asked for such an app as it made its store, and had it
// wait for the answer. The guest's other threads run meanwhile.
static void askForTheCalendarsFirst(Class store) {
    // Once, and known before anything is asked: the store that asks is made in
    // this way too, and so is the one the framework makes to say how it stands.
    static std::atomic<bool> asked{false};
    if (asked.exchange(true)) return;
    const SEL status = sel_registerName("authorizationStatusForEntityType:");
    const SEL ask = sel_registerName("requestAccessToEntityType:completion:");
    if (((NSInteger (*)(Class, SEL, NSUInteger))objc_msgSend)(store, status, 0) != 0) return;
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    id one = [[store alloc] init];
    ((void (*)(id, SEL, NSUInteger, void (^)(BOOL, NSError*)))objc_msgSend)(
        one, ask, 0, ^(BOOL, NSError*) { dispatch_semaphore_signal(answered); });
    {
        std::optional<LentGuestTurn> lent;
        if (ObjCBridge* guest = ObjCBridge::live()) lent.emplace(*guest);
        dispatch_semaphore_wait(answered, DISPATCH_TIME_FOREVER);
    }
    [one release];
    dispatch_release(answered);
}

static void readyTheCalendars() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class store = objc_getClass("EKEventStore");
        // iOS 17 has two questions where there was one, and refuses the one
        // without asking it. An app of the era means to read what is there.
        const SEL asked = sel_registerName("requestAccessToEntityType:completion:");
        const SEL events = sel_registerName("requestFullAccessToEventsWithCompletion:");
        const SEL reminders = sel_registerName("requestFullAccessToRemindersWithCompletion:");
        if ([store instancesRespondToSelector:events] && [store instancesRespondToSelector:reminders]) {
            Method m = class_getInstanceMethod(store, asked);
            IMP full = imp_implementationWithBlock(^(id self, NSUInteger entity, id completion) {
                ((void (*)(id, SEL, id))objc_msgSend)(self, entity == 0 ? events : reminders, completion);
            });
            class_replaceMethod(store, asked, full, m ? method_getTypeEncoding(m) : "v@:Q@?");
        }
        if (guestLinkedSdkTold() >= 6.0) return;
        Method m = class_getInstanceMethod(store, @selector(init));
        using Init = id (*)(id, SEL);
        const Init was = reinterpret_cast<Init>(method_getImplementation(m));
        IMP first = imp_implementationWithBlock(^id(id self) {
            askForTheCalendarsFirst(store);
            return was(self, @selector(init));
        });
        class_replaceMethod(store, @selector(init), first, method_getTypeEncoding(m));
    });
}

// The system's music picker, any way up. An iPhone's says it is upright alone,
// and UIKit raises where that is no way up the app has; until iOS 6 it showed
// the picker, and the games that are landscape alone put one up.
static const char* systemsMediaPicker() {
    static const char* const name = [] {
        Class picker = objc_getClass("MPMediaPickerController");
        Class ours = objc_allocateClassPair(picker, "Ios32SystemMediaPicker", 0);
        if (!ours) return "MPMediaPickerController";
        const SEL ways = @selector(supportedInterfaceOrientations);
        class_addMethod(ours, ways, imp_implementationWithBlock(^UIInterfaceOrientationMask(id) {
                            return UIInterfaceOrientationMaskAll;
                        }),
                        method_getTypeEncoding(class_getInstanceMethod(picker, ways)));
        objc_registerClassPair(ours);
        return "Ios32SystemMediaPicker";
    }();
    return name;
}
#endif

// The classes of these stores, each with its framework and the key of the words
// it is asked for in.
struct StoreClass {
    const char *name, *framework;
    __unsafe_unretained NSString* purpose;
};
static const StoreClass kStores[] = {
    {"ALAssetsLibrary", "AssetsLibrary", @"NSPhotoLibraryUsageDescription"},
    {"PHPhotoLibrary", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHFetchResult", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHAsset", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHCollection", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHAssetCollection", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHCollectionList", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHImageManager", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"PHCachingImageManager", "Photos", @"NSPhotoLibraryUsageDescription"},
    {"MPMediaLibrary", "MediaPlayer", @"NSAppleMusicUsageDescription"},
    {"MPMediaQuery", "MediaPlayer", @"NSAppleMusicUsageDescription"},
    {"MPMediaPickerController", "MediaPlayer", @"NSAppleMusicUsageDescription"},
    {"SKCloudServiceController", "StoreKit", @"NSAppleMusicUsageDescription"},
    {"CNContactStore", "Contacts", @"NSContactsUsageDescription"},
    {"EKEventStore", "EventKit", @"NSCalendarsUsageDescription"},
};

void actAsAStandaloneApp(const char* own, const char* shared) { keepHostDefaultsApart(@(own), @(shared)); }

// The system's own class for a guest that names one of these stores, or null
// where it is to have the stand-in.
static const char* systemsStore(const char* want) {
    if (!processIsTheGuest()) return nullptr;
    const auto it = std::find_if(std::begin(kStores), std::end(kStores),
                                 [&](const StoreClass& one) { return strcmp(one.name, want) == 0; });
    if (it == std::end(kStores) || !systemMayAsk(it->purpose)) return nullptr;
    // Asked before the guest's own library is opened, which is what is done for
    // a class nobody has.
    if (!classNameIsRegistered(want)) {
        const std::string path =
            std::string("/System/Library/Frameworks/") + it->framework + ".framework/" + it->framework;
        if (!dlopen(path.c_str(), RTLD_LAZY) || !classNameIsRegistered(want)) return nullptr;
    }
#if TARGET_OS_IPHONE
    if (strcmp(want, "EKEventStore") == 0) readyTheCalendars();
    if (strcmp(want, "MPMediaPickerController") == 0) return systemsMediaPicker();
#endif
    return want;
}

// Whether iCloud keeps a key-value store for this process, which it does by an
// identifier in the signature: a standalone app's has the one the app was shipped
// with (tweak/standalone/Entitlements.swift). To a process without one Foundation
// gives a store that keeps nothing, and says so by having no representation. Asked
// for the first guest that names the class, and of no other.
static bool iCloudKeepsAStore() {
    if (!processIsTheGuest()) return false;
    static const bool keeps = [] {
        @autoreleasepool {
            const bool has = [[NSUbiquitousKeyValueStore defaultStore] dictionaryRepresentation] != nil;
            NSLog(@"ios32: the guest's iCloud key-value store is %@",
                  has ? @"iCloud's" : @"its own: the app's signature names none");
            return has;
        }
    }();
    return keeps;
}

// The directory the system keeps for a group of apps that this process is of, or
// nil: in the launcher, and for a group that is not in a standalone app's
// signature.
static NSURL* systemsGroupDirectory(NSString* group) {
    if (!processIsTheGuest()) return nil;
    return [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
}
