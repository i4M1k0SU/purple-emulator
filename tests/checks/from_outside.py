"""What the system hands a standalone app from outside, and what it lets one do that is left.

A URL of the app's, a document it opens, a notification it scheduled: in the
launcher none of it is a guest's, since the launcher is the app the system
knows. A standalone app is the app to the system (docs/standalone.md), so what
comes is the guest's, told the way UIKit told an app of its time.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
from pathlib import Path

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402


def _cut(src: str, start: str, end: str = "\n}\n") -> str:
    """From `start` to the end of what it begins, as the file has it."""
    body = src[src.index(start):]
    return body[:body.index(end) + len(end)]


def _ran(driver: str, *args: str) -> list[str]:
    """What a driver written here says, built over the sources it includes."""
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "check.mm").write_text(driver)
        built = subprocess.run(["xcrun", "clang++", "-std=c++20", "-Wall", "-Wextra", "-Werror",
                                "-Wno-unused-function", "-Wno-unused-parameter", "-fno-objc-arc", "-I", str(ROOT), "-framework", "Foundation",
                                "-o", f"{tmp}/check", f"{tmp}/check.mm"], capture_output=True, text=True, timeout=120)
        check("the driver builds", (built.returncode, built.stderr[:1200]), (0, ""))
        return subprocess.run([f"{tmp}/check", *args], capture_output=True, text=True, timeout=60).stdout.splitlines()


@tier("mac")
def check_what_the_system_hands_an_app_reaches_the_guest() -> None:
    """A URL or a document that another app opens, and a notification that comes
    due or is tapped, and an item of its icon's menu, go to the guest: in its launch options where they came
    before it had launched, and to its delegate after. A document is named by
    the container the guest knows.

    An app from before iOS 8 had nobody to ask before it scheduled a
    notification or wrote on its icon. iOS 8 asked for it the first time it did,
    and then did what it had been told to. Until the answer what it asks of the
    application waits, in its order. One that takes a number or a notification
    away is no reason to ask."""
    print("\nwhat the system hands an app reaches the guest")
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    driver = _DRIVER.replace("@TELL@", _cut(chrome, "bool ObjCBridge::tellGuestToOpen("))
    said = _ran(driver)
    check("a URL and a notification from before the launch are what it is launched with", said[:4], [
        "held, nobody is told",
        "launched with: a URL app:start, from com.example.other, a notification 'due' {k = v;}",
        "the document is /guest/Documents/Inbox/a.txt",
        "nothing is left for the next launch",
    ])
    check("after it the delegate is told, by the callback it has", said[4:8], [
        "handleOpenURL: app:later",
        "handleOpenURL: file:///guest/Documents/Inbox/b.txt",
        "didReceiveLocalNotification: 'due' badge 3 {k = v;}",
        "...and nothing is shown over an app in front: 0",
    ])
    check("one that was dismissed is not told of, one that was opened is", said[8:10], [
        "dismissed: nothing",
        "didReceiveLocalNotification: 'due' badge 3 {k = v;}",
    ])
    check("an item of its icon's menu is what the app is launched with, or its delegate is told", said[10:13], [
        "launched with the item new",
        "performActionForShortcutItem: find",
        "...and what it says when it has done is taken",
    ])
    check("the picture of one it sets is where the home screen looks: a file by the link, one of its catalog by its name", said[13:14],
          ["Shipped/plus, Shipped/plus, Shipped/in/deep, Shipped/pad, glass, none"])
    said = said[:10] + said[14:]
    check("a number of nought and a cancel ask nobody", said[10:12], ["badge 0", "cancel all"])
    check("the first notification asks, and what follows waits for the answer", said[12:14],
          ["asked for 7", "waiting: nothing"])
    check("...and is done in its order, each as it was given", said[14:19],
          ["schedule 'first'", "cancel 'first'", "schedule 'second'", "badge 5", "cancel all"])
    check("...once: the person is not asked again", said[19:20], ["schedule 'third'"])
    check("...nor at a later launch, where nothing waits", _ran(driver, "allowed"),
          ["schedule 'at once'", "...is what it scheduled"])
    check("an app with a server is told there is no reaching it", said[20:21],
          ["didFailToRegister: NSCocoaErrorDomain 3000"])
    check("an app of iOS 8 asks for itself, and is told which of the ways it may use", said[21:], [
        "asked for 5",
        "didRegisterUserNotificationSettings: 4",
    ])


_DRIVER = r"""// Written by tests/checks/from_outside.py: the two files that hand it on, over an application and a
// notification centre that say what they are asked.
#include <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <string>
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
#define NSLog(...) ((void)0)
#pragma clang diagnostic ignored "-Wundeclared-selector"
static void say(NSString* what) { puts(what.UTF8String); }
static NSString* flat(NSDictionary* d) {
    return [[d.description stringByReplacingOccurrencesOfString:@"\n" withString:@""]
        stringByReplacingOccurrencesOfString:@"    " withString:@""];
}

static NSString* const UIApplicationLaunchOptionsURLKey = @"url";
static NSString* const UIApplicationLaunchOptionsSourceApplicationKey = @"from";
static NSString* const UIApplicationLaunchOptionsLocalNotificationKey = @"note";
static NSString* const UIApplicationOpenURLOptionsSourceApplicationKey = @"from";
static NSString* const UIApplicationLaunchOptionsShortcutItemKey = @"item";
@interface UIApplicationShortcutItem : NSObject
@property(copy) NSString* type;
@end
@implementation UIApplicationShortcutItem
@end
static UIApplicationShortcutItem* item(NSString* type) {
    UIApplicationShortcutItem* made = [[UIApplicationShortcutItem new] autorelease];
    made.type = type;
    return made;
}
@interface UIApplicationShortcutIcon : NSObject
@property(copy) NSString* name;
+ (instancetype)iconWithTemplateImageName:(NSString*)name;
@end
@implementation UIApplicationShortcutIcon
+ (instancetype)iconWithTemplateImageName:(NSString*)name {
    UIApplicationShortcutIcon* made = [[self new] autorelease];
    made.name = name;
    return made;
}
@end
static NSString* const UILocalNotificationDefaultSoundName = @"sound";
@interface UILocalNotification : NSObject <NSCopying>
@property(copy) NSDate* fireDate;
@property(copy) NSString *alertBody, *alertTitle, *soundName;
@property NSInteger applicationIconBadgeNumber;
@property(copy) NSDictionary* userInfo;
@end
@implementation UILocalNotification
- (id)copyWithZone:(NSZone*)zone {
    UILocalNotification* c = [UILocalNotification new];
    c.alertBody = self.alertBody;
    return c;
}
@end
enum { UIUserNotificationTypeNone = 0 };
@interface UIUserNotificationSettings : NSObject
@property NSUInteger types;
@property(copy) NSSet* categories;
+ (instancetype)settingsForTypes:(NSUInteger)types categories:(NSSet*)categories;
@end
@implementation UIUserNotificationSettings
+ (instancetype)settingsForTypes:(NSUInteger)types categories:(NSSet*)categories {
    UIUserNotificationSettings* s = [[self new] autorelease];
    s.types = types, s.categories = categories;
    return s;
}
@end
@interface UIApplication : NSObject
+ (instancetype)sharedApplication;
- (void)scheduleLocalNotification:(UILocalNotification*)note;
- (void)presentLocalNotificationNow:(UILocalNotification*)note;
- (void)cancelLocalNotification:(UILocalNotification*)note;
- (void)cancelAllLocalNotifications;
- (void)setApplicationIconBadgeNumber:(NSInteger)number;
- (void)registerUserNotificationSettings:(UIUserNotificationSettings*)settings;
@end
@implementation UIApplication
+ (instancetype)sharedApplication { static id it = [self new]; return it; }
- (void)scheduleLocalNotification:(UILocalNotification*)note { say([NSString stringWithFormat:@"schedule '%@'", note.alertBody]); }
- (void)presentLocalNotificationNow:(UILocalNotification*)note { say([NSString stringWithFormat:@"present '%@'", note.alertBody]); }
- (void)cancelLocalNotification:(UILocalNotification*)note { say([NSString stringWithFormat:@"cancel '%@'", note.alertBody]); }
- (void)cancelAllLocalNotifications { say(@"cancel all"); }
- (void)setApplicationIconBadgeNumber:(NSInteger)number { say([NSString stringWithFormat:@"badge %ld", number]); }
- (void)registerUserNotificationSettings:(UIUserNotificationSettings*)settings { (void)settings; say(@"UIKit's"); }
@end
@interface NSObject (Sends)
- (void)registerForRemoteNotificationTypes:(NSUInteger)types;
@end

typedef NSUInteger UNAuthorizationOptions, UNNotificationPresentationOptions;
enum { UNAuthorizationOptionBadge = 1, UNAuthorizationOptionSound = 2, UNAuthorizationOptionAlert = 4 };
enum { UNNotificationPresentationOptionNone = 0 };
static NSString* const UNNotificationDismissActionIdentifier = @"dismiss";
@interface UNNotificationContent : NSObject
@property(copy) NSString *body, *title;
@property(copy) NSNumber* badge;
@property(retain) id sound;
@property(copy) NSDictionary* userInfo;
@end
@implementation UNNotificationContent
@end
@interface UNNotificationRequest : NSObject
@property(retain) UNNotificationContent* content;
@end
@implementation UNNotificationRequest
@end
@interface UNNotification : NSObject
@property(retain) UNNotificationRequest* request;
@property(copy) NSDate* date;
@end
@implementation UNNotification
@end
@interface UNNotificationResponse : NSObject
@property(retain) UNNotification* notification;
@property(copy) NSString* actionIdentifier;
@end
@implementation UNNotificationResponse
@end
@class UNUserNotificationCenter;
@protocol UNUserNotificationCenterDelegate <NSObject>
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
       willPresentNotification:(UNNotification*)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done;
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
    didReceiveNotificationResponse:(UNNotificationResponse*)response
             withCompletionHandler:(void (^)(void))done;
@end
typedef enum { UNNotificationSettingDisabled = 1, UNNotificationSettingEnabled = 2 } UNNotificationSetting;
typedef enum { UNAuthorizationStatusNotDetermined = 0, UNAuthorizationStatusAuthorized = 2 } UNAuthorizationStatus;
static UNAuthorizationOptions g_allowed;
@interface UNNotificationSettings : NSObject
@end
@implementation UNNotificationSettings
- (UNNotificationSetting)of:(UNAuthorizationOptions)kind {
    return g_allowed & kind ? UNNotificationSettingEnabled : UNNotificationSettingDisabled;
}
- (UNAuthorizationStatus)authorizationStatus {
    return g_allowed ? UNAuthorizationStatusAuthorized : UNAuthorizationStatusNotDetermined;
}
- (UNNotificationSetting)alertSetting { return [self of:UNAuthorizationOptionAlert]; }
- (UNNotificationSetting)soundSetting { return [self of:UNAuthorizationOptionSound]; }
- (UNNotificationSetting)badgeSetting { return [self of:UNAuthorizationOptionBadge]; }
@end
static void (^g_answer)(BOOL, NSError*);
@interface UNUserNotificationCenter : NSObject
@property(assign) id<UNUserNotificationCenterDelegate> delegate;
+ (instancetype)currentNotificationCenter;
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options completionHandler:(void (^)(BOOL, NSError*))done;
- (void)getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings*))done;
@end
@implementation UNUserNotificationCenter
+ (instancetype)currentNotificationCenter { static id it = [self new]; return it; }
- (void)requestAuthorizationWithOptions:(UNAuthorizationOptions)options completionHandler:(void (^)(BOOL, NSError*))done {
    say([NSString stringWithFormat:@"asked for %lu", (unsigned long)options]);
    g_answer = [done copy];
}
- (void)getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings*))done {
    done([UNNotificationSettings new]);
}
@end

static bool processIsTheGuest() { return true; }
static double g_sdk = 5.0;
static double guestLinkedSdkTold() { return g_sdk; }
struct ObjCBridge {
    void *launch_options_ = nullptr, *launched_delegate_ = nullptr, *guest_application_ = nullptr;
    bool shut_down_ = false, died_ = false, launched_ = false;
    bool launched() const { return launched_; }
    void queueHostWork(void (^work)()) { work(); }
    NSString* guestContainerPath(NSString* path) {
        return [path stringByReplacingOccurrencesOfString:@"/container" withString:@"/guest"];
    }
    void setLaunchOptions(void* options);
    void handFromOutside(void* handed);
    void readyForOutside();
    void tellGuestOf(const char* callback, void* what, bool and_be_told = false);
    void tellGuestOfItem(void* item);
    NSBundle* app_ = nil;
    void* guestBundle() { return (void*)app_; }
    bool tellGuestToOpen(void* url, void* from);
};
@TELL@
#include "core/src/bridge/objc_bridge/handed_from_outside.mm"
struct Session { ObjCBridge* bridge; };
static Session* g_session;
@interface Ios32Runtime : NSObject
@end
@implementation Ios32Runtime
@end
@interface Ios32Runtime (FromOutside)
+ (void)openForTheGuest:(NSURL*)url from:(NSString*)app;
+ (void)chooseForTheGuest:(UIApplicationShortcutItem*)item;
+ (void)hearOfNotifications;
@end
#include "core/host/guest_runtime/from_outside.mm"

@interface Delegate : NSObject
@end
@implementation Delegate
- (BOOL)application:(id)app handleOpenURL:(NSURL*)url {
    (void)app;
    say([@"handleOpenURL: " stringByAppendingString:url.absoluteString]);
    return YES;
}
- (void)application:(id)app didReceiveLocalNotification:(UILocalNotification*)note {
    (void)app;
    say([NSString stringWithFormat:@"didReceiveLocalNotification: '%@' badge %ld %@", note.alertBody,
                                   note.applicationIconBadgeNumber, flat(note.userInfo)]);
}
- (void)application:(id)app performActionForShortcutItem:(UIApplicationShortcutItem*)item completionHandler:(void (^)(BOOL))done {
    (void)app;
    say([@"performActionForShortcutItem: " stringByAppendingString:item.type]);
    done(YES);
    say(@"...and what it says when it has done is taken");
}
- (void)application:(id)app didFailToRegisterForRemoteNotificationsWithError:(NSError*)error {
    (void)app;
    say([NSString stringWithFormat:@"didFailToRegister: %@ %ld", error.domain, error.code]);
}
- (void)application:(id)app didRegisterUserNotificationSettings:(UIUserNotificationSettings*)settings {
    (void)app;
    say([NSString stringWithFormat:@"didRegisterUserNotificationSettings: %lu", settings.types]);
}
@end
static void turn() { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]]; }
// The person's answer: the ways they allow. The call that asked is told no whatever it was, as measured.
static void answer(UNAuthorizationOptions allowed) {
    void (^then)(BOOL, NSError*) = g_answer;
    g_allowed = allowed;
    dispatch_sync(dispatch_get_global_queue(0, 0), ^{ then(NO, nil); });
    turn();
}

int main(int argc, char**) {
    @autoreleasepool {
        if (argc > 1) {  // An app that was allowed to at an earlier launch.
            g_allowed = 7;
            ObjCBridge again;
            again.readyForOutside();
            turn();
            UILocalNotification* note = [UILocalNotification new];
            note.alertBody = @"at once";
            [UIApplication.sharedApplication scheduleLocalNotification:note];
            say(@"...is what it scheduled");
            return 0;
        }
        [Ios32Runtime hearOfNotifications];
        id<UNUserNotificationCenterDelegate> centre = UNUserNotificationCenter.currentNotificationCenter.delegate;
        UNNotification* due = [UNNotification new];
        due.request = [UNNotificationRequest new];
        due.request.content = [UNNotificationContent new];
        due.request.content.body = @"due";
        due.request.content.badge = @3;
        due.request.content.userInfo = @{@"k" : @"v"};
        UNNotificationResponse* response = [UNNotificationResponse new];
        response.notification = due;
        response.actionIdentifier = @"default";
        ObjCBridge bridge;
        Session session{&bridge};
        bridge.launched_delegate_ = (void*)[Delegate new];

        // Before there is a session, and before the guest has launched in it.
        [Ios32Runtime openForTheGuest:[NSURL URLWithString:@"app:start"] from:@"com.example.other"];
        g_session = &session;
        [centre userNotificationCenter:nil didReceiveNotificationResponse:response withCompletionHandler:^{}];
        say(@"held, nobody is told");
        bridge.setLaunchOptions((void*)takeWhatWasHanded());
        NSDictionary* options = (NSDictionary*)bridge.launch_options_;
        UILocalNotification* note = options[@"note"];
        say([NSString stringWithFormat:@"launched with: a URL %@, from %@, a notification '%@' %@", options[@"url"],
                                       options[@"from"], note.alertBody, flat(note.userInfo)]);
        [Ios32Runtime openForTheGuest:[NSURL fileURLWithPath:@"/container/Documents/Inbox/a.txt"] from:nil];
        bridge.setLaunchOptions((void*)takeWhatWasHanded());
        say([@"the document is " stringByAppendingString:[((NSDictionary*)bridge.launch_options_)[@"url"] path]]);
        bridge.setLaunchOptions((void*)takeWhatWasHanded());
        say(bridge.launch_options_ ? @"something is" : @"nothing is left for the next launch");

        bridge.launched_ = true;
        [Ios32Runtime openForTheGuest:[NSURL URLWithString:@"app:later"] from:nil];
        [Ios32Runtime openForTheGuest:[NSURL fileURLWithPath:@"/container/Documents/Inbox/b.txt"] from:nil];
        [centre userNotificationCenter:nil willPresentNotification:due
                 withCompletionHandler:^(UNNotificationPresentationOptions shown) {
                     say([NSString stringWithFormat:@"...and nothing is shown over an app in front: %lu", (unsigned long)shown]);
                 }];
        response.actionIdentifier = @"dismiss";
        [centre userNotificationCenter:nil didReceiveNotificationResponse:response withCompletionHandler:^{
            say(@"dismissed: nothing");
        }];
        response.actionIdentifier = @"default";
        [centre userNotificationCenter:nil didReceiveNotificationResponse:response withCompletionHandler:^{}];

        bridge.launched_ = false;
        [Ios32Runtime chooseForTheGuest:item(@"new")];
        bridge.setLaunchOptions((void*)takeWhatWasHanded());
        say([@"launched with the item " stringByAppendingString:((UIApplicationShortcutItem*)((NSDictionary*)bridge.launch_options_)[@"item"]).type]);
        bridge.launched_ = true;
        [Ios32Runtime chooseForTheGuest:item(@"find")];

        // An app with pictures that are files, one of them in a directory and one for an iPad alone.
        NSString* at = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:[at stringByAppendingPathComponent:@"in"]
                                withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString* file in @[ @"plus@2x.png", @"in/deep.png", @"pad@2x~ipad.png", @"glasses.png" ])
            [NSData.data writeToFile:[at stringByAppendingPathComponent:file] atomically:NO];
        bridge.app_ = [NSBundle bundleWithPath:at];
        bridge.readyForOutside();
        bridge.readyForOutside();
        NSMutableArray* names = [NSMutableArray array];
        for (NSString* name in @[ @"plus", @"plus.png", @"in/deep", @"pad", @"glass" ])
            [names addObject:[UIApplicationShortcutIcon iconWithTemplateImageName:name].name];
        [names addObject:[UIApplicationShortcutIcon iconWithTemplateImageName:(NSString* _Nonnull)nil].name ?: @"none"];
        say([names componentsJoinedByString:@", "]);
        [NSFileManager.defaultManager removeItemAtPath:at error:nil];

        UIApplication* app = UIApplication.sharedApplication;
        [app setApplicationIconBadgeNumber:0];
        [app cancelAllLocalNotifications];
        UILocalNotification* made = [UILocalNotification new];
        made.alertBody = @"first";
        [app scheduleLocalNotification:made];
        [app cancelLocalNotification:made];
        made.alertBody = @"second";
        [app scheduleLocalNotification:made];
        [app setApplicationIconBadgeNumber:5];
        [app cancelAllLocalNotifications];
        say(@"waiting: nothing");
        answer(7);
        made.alertBody = @"third";
        [app scheduleLocalNotification:made];
        [app registerForRemoteNotificationTypes:7];

        g_sdk = 8.0;
        bridge.readyForOutside();
        [app registerUserNotificationSettings:[UIUserNotificationSettings settingsForTypes:5 categories:nil]];
        answer(6);
    }
}
"""


@tier("mac")
def check_the_calendars_are_asked_for_the_way_the_system_asks_now() -> None:
    """An app from before iOS 6 made a store and read it, and iOS 6 asked for it
    as the store was made. One since asks with a method that iOS 17 refuses
    without a question. The framework makes a store of its own to say how the
    permission stands, and that one is made by the same initialiser."""
    print("\nthe calendars are asked for the way the system asks now")
    stores = (ROOT / "core/src/bridge/objc_bridge/stores_of_the_system.mm").read_text()
    driver = _CALENDAR_DRIVER.replace("@STORES@", _cut(stores, "static void askForTheCalendarsFirst(") +
                                      _cut(stores, "static void readyTheCalendars("))
    check("an app of iOS 5 waits for the answer as it makes its store, and is not asked for again",
          _ran(driver, "5.0"), ["asked for full access to events", "the turn is lent", "answered", "the turn is back",
                                "a store", "another store"])
    check("...and one whose answer is known does not", _ran(driver, "5.0", "answered"), ["a store", "another store"])
    check("an app of iOS 9 asks for itself, the question of now in the place of its own", _ran(driver, "9.0"),
          ["a store", "another store", "asked for full access to events", "answered", "the guest is told 1",
           "asked for full access to reminders", "answered", "the guest is told 1"])


_CALENDAR_DRIVER = r"""// Written by tests/checks/from_outside.py: how the calendars are asked for, over a store that answers.
#include <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <atomic>
#include <cstdio>
#include <optional>
static double g_sdk;
static NSInteger g_status;
static double guestLinkedSdkTold() { return g_sdk; }
struct ObjCBridge {
    static ObjCBridge* live() { static ObjCBridge it; return &it; }
};
struct LentGuestTurn {
    explicit LentGuestTurn(ObjCBridge&) { puts("the turn is lent"); }
    ~LentGuestTurn() { puts("the turn is back"); }
};
@interface EKEventStore : NSObject
@end
@implementation EKEventStore
+ (NSInteger)authorizationStatusForEntityType:(NSUInteger)entity {
    [[[self alloc] init] release];
    return g_status;
}
- (void)answer:(void (^)(BOOL, NSError*))done {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{
        puts("answered");
        g_status = 3;
        done(YES, nil);
    });
}
- (void)requestAccessToEntityType:(NSUInteger)entity completion:(void (^)(BOOL, NSError*))done { done(NO, nil); }
- (void)requestFullAccessToEventsWithCompletion:(void (^)(BOOL, NSError*))done {
    puts("asked for full access to events");
    [self answer:done];
}
- (void)requestFullAccessToRemindersWithCompletion:(void (^)(BOOL, NSError*))done {
    puts("asked for full access to reminders");
    [self answer:done];
}
@end
@STORES@
int main(int argc, char** argv) {
    @autoreleasepool {
        setvbuf(stdout, nullptr, _IOLBF, 0);
        g_sdk = atof(argv[1]);
        g_status = argc > 2 ? 3 : 0;
        readyTheCalendars();
        EKEventStore* store = [[EKEventStore alloc] init];
        puts("a store");
        [[[EKEventStore alloc] init] release];
        puts("another store");
        for (NSUInteger entity = 0; g_sdk >= 6 && entity < 2; ++entity) {
            dispatch_semaphore_t told = dispatch_semaphore_create(0);
            [store requestAccessToEntityType:entity completion:^(BOOL granted, NSError*) {
                printf("the guest is told %d\n", granted);
                dispatch_semaphore_signal(told);
            }];
            dispatch_semaphore_wait(told, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        }
    }
}
"""


@tier("mac")
def check_an_app_that_plays_in_the_background_is_heard_there() -> None:
    """The OpenAL engine stops as the app is left, because the launcher declares
    no background audio and is suspended anyway. A standalone app has the modes
    its own Info.plist declares. One that declares audio went on playing on a
    device, under the categories that are heard with the screen dark."""
    print("\nan app that plays in the background is heard there")
    engine = (ROOT / "core/src/al_engine.mm").read_text()
    said = _ran(_AUDIO_DRIVER.replace("@HEARD@", _cut(engine, "bool heardInTheBackground() {")))
    check("a standalone app that declares it, under a playback category", said, [
        "the app, audio, AVAudioSessionCategoryPlayback: 1",
        "the app, audio, AVAudioSessionCategoryPlayAndRecord: 1",
        "the app, audio, AVAudioSessionCategorySoloAmbient: 0",
        "the app, location, AVAudioSessionCategoryPlayback: 0",
        "the app, nothing, AVAudioSessionCategoryPlayback: 0",
        "the launcher, audio, AVAudioSessionCategoryPlayback: 0",
    ])
    observed = engine[engine.index("void observeTheSystem() {"):]
    observed = observed[:observed.index("\n}\n")]
    check("the engine is told of the background only where it is to stop",
          (observed.count("SystemEvent::kEnteredBackground"),
           len(re.findall(r"!heardInTheBackground\(\)\)\s*queueSystem\(SystemEvent::kEnteredBackground", observed))),
          (2, 2))


_AUDIO_DRIVER = r"""// Written by tests/checks/from_outside.py: whether an app is heard as it is left.
#include <Foundation/Foundation.h>
#include <cstdio>
static NSString* const AVAudioSessionCategoryPlayback = @"AVAudioSessionCategoryPlayback";
static NSString* const AVAudioSessionCategoryPlayAndRecord = @"AVAudioSessionCategoryPlayAndRecord";
static NSArray* g_modes;
static bool g_guest;
static bool processIsTheGuest() { return g_guest; }
@interface AVAudioSession : NSObject
@property(copy) NSString* category;
+ (instancetype)sharedInstance;
@end
@implementation AVAudioSession
+ (instancetype)sharedInstance { static id it = [self new]; return it; }
@end
@interface Bundle : NSObject
@end
@implementation Bundle
+ (instancetype)mainBundle { return [[self new] autorelease]; }
- (id)objectForInfoDictionaryKey:(NSString*)key { return [key isEqualToString:@"UIBackgroundModes"] ? g_modes : nil; }
@end
#define NSBundle Bundle
@HEARD@
int main() {
    @autoreleasepool {
        auto ask = [](bool guest, NSString* mode, NSString* category) {
            g_guest = guest, g_modes = mode ? @[ mode ] : nil;
            AVAudioSession.sharedInstance.category = [@"AVAudioSessionCategory" stringByAppendingString:category];
            printf("%s, %s, %s: %d\n", guest ? "the app" : "the launcher", mode ? mode.UTF8String : "nothing",
                   AVAudioSession.sharedInstance.category.UTF8String, heardInTheBackground());
        };
        ask(true, @"audio", @"Playback");
        ask(true, @"audio", @"PlayAndRecord");
        ask(true, @"audio", @"SoloAmbient");
        ask(true, @"location", @"Playback");
        ask(true, nil, @"Playback");
        ask(false, @"audio", @"Playback");
    }
}
"""
