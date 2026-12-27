// Part of core/src/bridge/objc_bridge.mm: what the system hands an app from outside -- a URL, a document, a notification -- and the person's leave to notify.
//
// Nothing outside reaches a guest of the launcher: what the system opens or
// delivers there is the launcher's. A standalone app is the app to the system,
// so what comes is the guest's, and its delegate is told the way UIKit told one
// of its time: in the launch options where the app was started for it, and
// otherwise by one of the three URL callbacks or by
// -application:didReceiveLocalNotification:.
//
// What is handed is a dictionary with the keys of UIKit's launch options,
// whichever way it goes on. See core/host/guest_runtime/from_outside.mm.

#if TARGET_OS_IPHONE
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// A document is in the app's Inbox by the name the system has for the
// container, and the guest has a shorter one. See guestContainerPath, which is
// asked for the directory: it makes one of what it is asked for.
static NSDictionary* handedAsNamed(NSDictionary* handed, NSString* (^named)(NSString*)) {
    NSURL* url = handed[UIApplicationLaunchOptionsURLKey];
    if (!url.isFileURL) return handed;
    NSMutableDictionary* as = [[handed mutableCopy] autorelease];
    as[UIApplicationLaunchOptionsURLKey] =
        [NSURL fileURLWithPath:[named(url.path.stringByDeletingLastPathComponent)
                                   stringByAppendingPathComponent:url.lastPathComponent]];
    return as;
}
#endif

void ObjCBridge::setLaunchOptions(void* options) {
#if TARGET_OS_IPHONE
    NSDictionary* as = handedAsNamed((NSDictionary*)options, ^(NSString* path) { return guestContainerPath(path); });
    [(id)launch_options_ release];
    launch_options_ = (void*)[as copy];
#else
    (void)options;
#endif
}

void ObjCBridge::handFromOutside(void* handed_v) {
#if TARGET_OS_IPHONE
    NSDictionary* handed =
        handedAsNamed((NSDictionary*)handed_v, ^(NSString* path) { return guestContainerPath(path); });
    if (NSURL* url = handed[UIApplicationLaunchOptionsURLKey])
        tellGuestToOpen((void*)url, (void*)handed[UIApplicationLaunchOptionsSourceApplicationKey]);
    if (id note = handed[UIApplicationLaunchOptionsLocalNotificationKey])
        tellGuestOf("application:didReceiveLocalNotification:", (void*)note);
#else
    (void)handed_v;
#endif
}

// One of the callbacks of the guest's delegate that take the application and
// one thing more, on a turn of its own; or nothing, where it has no such method.
void ObjCBridge::tellGuestOf(const char* callback, void* what) {
#if TARGET_OS_IPHONE
    id del = (id)launched_delegate_;
    const SEL told = sel_registerName(callback);
    if (!del || ![del respondsToSelector:told]) return;
    id thing = (id)what;
    queueHostWork(^{
        if (shut_down_ || died_) return;
        id app = guest_application_ ? (id)guest_application_ : UIApplication.sharedApplication;
        ((void (*)(id, SEL, id, id))objc_msgSend)(del, told, app, thing);
    });
#else
    (void)callback;
    (void)what;
#endif
}

#if TARGET_OS_IPHONE
// -- the person's leave to notify --
//
// Until iOS 8 an app scheduled a notification and wrote a number on its icon,
// and there was nobody to ask. iOS 8 asked for such an app the first time it
// did either, and then did what it had been told to. So here: what the guest
// asks of the application meanwhile waits for the answer, in its order.
//
// In a standalone app alone. The launcher would be asking in its own name, for
// notifications that then start the launcher.
struct Notifying {
    enum { Unasked, Asking, Asked } state = Unasked;
    NSMutableArray* waiting = [NSMutableArray new];
    ObjCBridge* guest = nullptr;
};
static Notifying& notifying() {
    static Notifying it;
    return it;
}

// Asks for `kinds`, or has them asked for already, and says on the main thread
// which of them the person lets the app use. Read off the settings and not the
// answer: iOS 27.3's first one, as 許可 is pressed, is no.
static void askToNotify(UNAuthorizationOptions kinds, void (^then)(UNAuthorizationOptions)) {
    UNUserNotificationCenter* centre = [UNUserNotificationCenter currentNotificationCenter];
    [centre requestAuthorizationWithOptions:kinds
                          completionHandler:^(BOOL, NSError* error) {
        if (error) NSLog(@"ios32: whether the app may notify was not asked: %@", error);
        [centre getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings* now) {
            UNAuthorizationOptions given = 0;
            if (now.alertSetting == UNNotificationSettingEnabled) given |= UNAuthorizationOptionAlert;
            if (now.soundSetting == UNNotificationSettingEnabled) given |= UNAuthorizationOptionSound;
            if (now.badgeSetting == UNNotificationSettingEnabled) given |= UNAuthorizationOptionBadge;
            given &= kinds;
            NSLog(@"ios32: of the ways to notify %lu the person lets the app use %lu", (unsigned long)kinds,
                  (unsigned long)given);
            dispatch_async(dispatch_get_main_queue(), ^{ then(given); });
        }];
    }];
}

// Does `it` on the main thread, after the person has been asked. `asks` says
// whether this is something to ask for: taking a number or a notification away
// is not, but it waits its turn where something else has asked.
static void onceNotifyingIsAsked(bool asks, void (^it)()) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ onceNotifyingIsAsked(asks, it); });
        return;
    }
    Notifying& now = notifying();
    if (now.state == Notifying::Asked || (now.state == Notifying::Unasked && !asks)) {
        it();
        return;
    }
    [now.waiting addObject:[[it copy] autorelease]];
    if (now.state == Notifying::Asking) return;
    now.state = Notifying::Asking;
    askToNotify(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge,
                ^(UNAuthorizationOptions) {
                    Notifying& then = notifying();
                    then.state = Notifying::Asked;
                    for (void (^one)() in [[then.waiting copy] autorelease]) one();
                    [then.waiting removeAllObjects];
                });
}

// UIApplication's part of it, for a guest linked before iOS 8.
static void askBeforeNotifying() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Asked at an earlier launch, there is nothing to wait for, and an app
        // that counts what it has scheduled finds it there.
        [[UNUserNotificationCenter currentNotificationCenter]
            getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings* now) {
                if (now.authorizationStatus == UNAuthorizationStatusNotDetermined) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (notifying().state == Notifying::Unasked) notifying().state = Notifying::Asked;
                });
            }];
        Class app = [UIApplication class];
        // Each around the method it replaces, with the object it was given as it
        // was then: an app fills one notification in again for the next.
        for (SEL sel : {@selector(scheduleLocalNotification:), @selector(presentLocalNotificationNow:),
                        @selector(cancelLocalNotification:)}) {
            Method m = class_getInstanceMethod(app, sel);
            if (!m) continue;
            using Take = void (*)(id, SEL, id);
            const Take was = reinterpret_cast<Take>(method_getImplementation(m));
            const bool asks = sel != @selector(cancelLocalNotification:);
            IMP then = imp_implementationWithBlock(^(id self, id note) {
                id as_it_is = [[note copy] autorelease];
                onceNotifyingIsAsked(asks, ^{ was(self, sel, as_it_is); });
            });
            class_replaceMethod(app, sel, then, method_getTypeEncoding(m));
        }
        if (Method m = class_getInstanceMethod(app, @selector(cancelAllLocalNotifications))) {
            using Do = void (*)(id, SEL);
            const Do was = reinterpret_cast<Do>(method_getImplementation(m));
            IMP then = imp_implementationWithBlock(^(id self) {
                onceNotifyingIsAsked(false, ^{ was(self, @selector(cancelAllLocalNotifications)); });
            });
            class_replaceMethod(app, @selector(cancelAllLocalNotifications), then, method_getTypeEncoding(m));
        }
        if (Method m = class_getInstanceMethod(app, @selector(setApplicationIconBadgeNumber:))) {
            using Set = void (*)(id, SEL, NSInteger);
            const Set was = reinterpret_cast<Set>(method_getImplementation(m));
            IMP then = imp_implementationWithBlock(^(id self, NSInteger number) {
                // Nought is what an app writes as it starts, whether or not it
                // ever wrote anything else.
                onceNotifyingIsAsked(number != 0, ^{
                    was(self, @selector(setApplicationIconBadgeNumber:), number);
                });
            });
            class_replaceMethod(app, @selector(setApplicationIconBadgeNumber:), then, method_getTypeEncoding(m));
        }
        // An app that has a server to notify it asks in this way, and on iOS 8
        // that was the question. UIKit does nothing now and tells nobody. The
        // answer is what a device says of an app without the entitlement, and
        // the signature here has none.
        const SEL server = @selector(registerForRemoteNotificationTypes:);
        IMP then = imp_implementationWithBlock(^(id, NSUInteger) {
            onceNotifyingIsAsked(true, ^{
                NSError* none = [NSError errorWithDomain:NSCocoaErrorDomain
                                                    code:3000
                                                userInfo:@{NSLocalizedDescriptionKey :
                                                               @"no valid 'aps-environment' entitlement string "
                                                               @"found for application"}];
                if (ObjCBridge* guest = notifying().guest)
                    guest->tellGuestOf("application:didFailToRegisterForRemoteNotificationsWithError:", (void*)none);
            });
        });
        class_replaceMethod(app, server, then, "v@:Q");
    });
}

// And an app of iOS 8 or 9 asks for itself, and its delegate is told what came
// of it. UIKit would tell the host's.
static void answerNotificationSettings() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class app = [UIApplication class];
        const SEL asks = @selector(registerUserNotificationSettings:);
        Method m = class_getInstanceMethod(app, asks);
        if (!m) return;
        IMP then = imp_implementationWithBlock(^(id self, UIUserNotificationSettings* settings) {
            // The kinds have the same numbers in both.
            const UNAuthorizationOptions kinds = settings.types & (UNAuthorizationOptionAlert |
                                                                   UNAuthorizationOptionSound |
                                                                   UNAuthorizationOptionBadge);
            askToNotify(kinds, ^(UNAuthorizationOptions given) {
                UIUserNotificationSettings* now = [UIUserNotificationSettings settingsForTypes:given
                                                                                    categories:settings.categories];
                if (ObjCBridge* guest = notifying().guest)
                    guest->tellGuestOf("application:didRegisterUserNotificationSettings:", (void*)now);
            });
        });
        class_replaceMethod(app, asks, then, method_getTypeEncoding(m));
    });
}

#pragma clang diagnostic pop
#endif

// Once a session, before any code of the guest's.
void ObjCBridge::readyForOutside() {
#if TARGET_OS_IPHONE
    if (!processIsTheGuest()) return;
    notifying().guest = this;
    if (guestLinkedSdkTold() < 8.0) askBeforeNotifying();
    else answerNotificationSettings();
#endif
}
