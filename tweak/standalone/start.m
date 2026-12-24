// What a standalone app's process begins as: the one program in its bundle
// (docs/standalone.md). It loads Purple Emulator from where the add-on's package
// has it and goes on as its main(), so that an app that is installed runs the
// one the device has now, and not the one it was installed with.
#import <Foundation/Foundation.h>

#include <TargetConditionals.h>
#include <dlfcn.h>
#include <unistd.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

#ifndef PURPLE_HOST
#define PURPLE_HOST "/var/jb/Library/PurpleAddon/ios32.app/ios32"
#endif

// Without it -- the package was removed, or what is there does not load -- an
// app that only closed again would say nothing of why.
static NSString *g_why;

#if TARGET_OS_IPHONE
@interface StandaloneWithoutHost : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation StandaloneWithoutHost
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
    const BOOL japanese = [NSLocale.preferredLanguages.firstObject hasPrefix:@"ja"];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:japanese ? @"Purple Addon を読み込めません" : @"Purple Addon could not be loaded"
                         message:g_why ?: (japanese ? @"このアプリの起動には Purple Addon が必要です。インストールしてから、もう一度開いてください。"
                                                    : @"This app needs Purple Addon to start. Install it, then open the app again.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) { exit(1); }]];
    [self.window.rootViewController presentViewController:alert animated:YES completion:nil];
    return YES;
}
@end
#endif

int main(int argc, char **argv) {
    @autoreleasepool {
        void *host = dlopen(PURPLE_HOST, RTLD_NOW | RTLD_GLOBAL);
        const char *said = host ? NULL : dlerror();
        int (*const go)(int, char **) = host ? (int (*)(int, char **))dlsym(host, "main") : NULL;
        if (go) return go(argc, argv);
        if (access(PURPLE_HOST, F_OK) == 0) g_why = said ? @(said) : @"main";
        NSLog(@"PurpleAddon: the host did not load: %s", said ?: "it has no main");
    }
#if TARGET_OS_IPHONE
    return UIApplicationMain(argc, argv, nil, @"StandaloneWithoutHost");
#else
    return 1;
#endif
}
