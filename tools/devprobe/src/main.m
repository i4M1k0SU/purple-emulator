// The measurement app: a window with one line of text, and the cases.
//
// It stays where it is when the cases are done. A launcher that runs it, as
// Purple Emulator's crawl and autolaunch do, reads a guest that exits by
// itself as one that ended badly, and on the device it is closed from the
// app switcher.

#import <UIKit/UIKit.h>

#import "runner.h"
#include "runner_core.h"

@interface DPAppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@property (strong, nonatomic) UILabel *label;
@end

@implementation DPAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    // A URL that opened the app may ask for some cases alone
    // (devprobe://?only=NAME): see runner.h.
    id url = options[UIApplicationLaunchOptionsURLKey];
    DPOpenOutput([url isKindOfClass:[NSURL class]] ? url : nil);
    DPRunLaunchCases();

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor whiteColor];
    self.label = [[UILabel alloc] initWithFrame:CGRectMake(20, 60, 280, 60)];
    self.label.numberOfLines = 2;
    self.label.text = @"devprobe: running";
    [root.view addSubview:self.label];
    // iOS 9 ends an app whose window has no root controller when launching is over.
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];

    // The window up and the launch over before the first case: the alert's
    // case needs something to present from.
    UILabel *label = self.label;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       DPRunCases(^(NSUInteger lines) {
                           label.text = [NSString stringWithFormat:@"devprobe: done %lu",
                                                                   (unsigned long)lines];
                       });
                   });
    return YES;
}

// A URL that comes while the app runs -- the one it was launched with comes
// here too -- cannot change what this launch runs: what it asks is said,
// and the app is to be closed and opened with it again.
- (BOOL)application:(UIApplication *)application
              openURL:(NSURL *)url
    sourceApplication:(NSString *)sourceApplication
           annotation:(id)annotation {
    char asked[256];
    NSString *now = DPAskedFor() ?: @"";
    NSString *wants = dp_only_from_query(url.query.UTF8String, asked, sizeof asked)
                          ? [NSString stringWithUTF8String:asked] ?: @""
                          : @"";
    if (![wants isEqualToString:now]) {
        NSLog(@"devprobe: %@ asks for %@, and this launch runs %@: close the app and open the URL again", url,
              wants.length ? wants : @"every case", now.length ? now : @"every case");
        self.label.text = @"devprobe: already running; close it and open the URL again";
    }
    return YES;
}

@end

// A case of the application itself needs one of its own, and it is made before
// there is a delegate to read a URL: a launch that Documents/devprobe-only asks
// for NAME has the application DPApplication_NAME and the delegate
// DPDelegate_NAME, or one with no method at all, where the case has written
// them (fw_application.m). The probe then starts as the launch is over.
static Class DPOwnClass(NSString *kind) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *asked = [NSString stringWithContentsOfFile:[docs stringByAppendingPathComponent:@"devprobe-only"]
                                                encoding:NSUTF8StringEncoding
                                                   error:NULL];
    asked = [asked stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return asked.length ? NSClassFromString([kind stringByAppendingString:asked]) : Nil;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        Class own = DPOwnClass(@"DPApplication_");
        if (!own) return UIApplicationMain(argc, argv, nil, NSStringFromClass([DPAppDelegate class]));
        static DPAppDelegate *probe;
        static id heard;
        heard = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                        [[NSNotificationCenter defaultCenter] removeObserver:heard];
                        probe = [DPAppDelegate new];
                        [probe application:note.object didFinishLaunchingWithOptions:note.userInfo];
                    }];
        return UIApplicationMain(argc, argv, NSStringFromClass(own),
                                 NSStringFromClass(DPOwnClass(@"DPDelegate_") ?: [NSObject class]));
    }
}
