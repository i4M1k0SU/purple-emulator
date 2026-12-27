// Part of core/host/guest_runtime.mm: what the system hands a standalone app from outside.
//
// A URL of the app's, a document it opens, a notification it scheduled, an item of
// its icon's menu: in the launcher none of it is a guest's, and here all of it is.
// Each is a dictionary with the keys of UIKit's launch options. What comes before
// the guest has launched is what it is launched with, and what comes after is told
// to its delegate (core/src/bridge/objc_bridge/handed_from_outside.mm).
static NSMutableDictionary* g_handed = [NSMutableDictionary new];

static void handToTheGuest(NSDictionary* handed) {
    if (g_session && g_session->bridge && g_session->bridge->launched())
        g_session->bridge->handFromOutside((void*)handed);
    else
        [g_handed addEntriesFromDictionary:handed];
}

// Once, by the launch.
static NSDictionary* takeWhatWasHanded() {
    NSDictionary* handed = g_handed.count ? [[g_handed copy] autorelease] : nil;
    [g_handed removeAllObjects];
    return handed;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// The notification an app of the time was given: what it had scheduled, and
// the system keeps as one of its own kind.
static UILocalNotification* asScheduled(UNNotification* arrived) {
    UNNotificationContent* content = arrived.request.content;
    UILocalNotification* note = [[UILocalNotification new] autorelease];
    note.fireDate = arrived.date;
    note.alertBody = content.body.length ? content.body : nil;
    note.alertTitle = content.title.length ? content.title : nil;
    note.applicationIconBadgeNumber = content.badge.integerValue;
    if (content.sound) note.soundName = UILocalNotificationDefaultSoundName;
    if (content.userInfo.count) note.userInfo = content.userInfo;
    return note;
}

@interface Ios32Notified : NSObject <UNUserNotificationCenterDelegate>
@end

@implementation Ios32Notified
// One that comes due while the app is in front was told to the app, and nothing
// was shown.
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
       willPresentNotification:(UNNotification*)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    handToTheGuest(@{UIApplicationLaunchOptionsLocalNotificationKey : asScheduled(notification)});
    done(UNNotificationPresentationOptionNone);
}
// One the person opened, which brought the app to the front or started it.
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
    didReceiveNotificationResponse:(UNNotificationResponse*)response
             withCompletionHandler:(void (^)(void))done {
    if (![response.actionIdentifier isEqualToString:UNNotificationDismissActionIdentifier])
        handToTheGuest(
            @{UIApplicationLaunchOptionsLocalNotificationKey : asScheduled(response.notification)});
    done();
}
@end

#pragma clang diagnostic pop

@implementation Ios32Runtime (FromOutside)

+ (void)openForTheGuest:(NSURL*)url from:(NSString*)app {
    NSMutableDictionary* handed =
        [NSMutableDictionary dictionaryWithObject:url forKey:UIApplicationLaunchOptionsURLKey];
    if (app) handed[UIApplicationLaunchOptionsSourceApplicationKey] = app;
    handToTheGuest(handed);
}

+ (void)chooseForTheGuest:(UIApplicationShortcutItem*)item {
    handToTheGuest(@{UIApplicationLaunchOptionsShortcutItemKey : item});
}

+ (void)hearOfNotifications {
    // The centre keeps no hold of it.
    static Ios32Notified* const notified = [Ios32Notified new];
    [UNUserNotificationCenter currentNotificationCenter].delegate = notified;
}

@end
