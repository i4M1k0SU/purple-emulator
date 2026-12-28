// Whether an object a framework answers with is still there once the pool it
// may have been put in has gone, for a program that kept its address and took
// no reference.
//
// A program of the era that forgot a -retain ran for as long as the framework
// kept the object itself: a font from its cache, a picture asked for by name,
// the path of the bundle. What a framework makes for the asking goes with the
// pool. Purple Emulator has the frameworks of today's system behind it, and
// what those keep is not what the era's did.
//
// Lines fw.kept.<what>: whether it is there once the pool has gone, and once
// more a second later; and whether the next ask answers the same object.

#import <UIKit/UIKit.h>

#import "devprobe.h"
#import "fw_common.h"

@interface FWKeptBox : UIResponder
@property (nonatomic, weak) id object;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *said;
@property (nonatomic, copy) id (^ask)(void);
@end
@implementation FWKeptBox
@synthesize object, name, said, ask;
@end

static NSMutableArray *s_boxes;

static void FWKept(NSString *name, id (^ask)(void)) {
    FWKeptBox *box = [[FWKeptBox alloc] init];
    box.name = name;
    box.ask = ask;
    @try {
        @autoreleasepool {
            id answer = ask();
            box.object = answer;
            if (!answer) box.said = @"nil";
        }
        @autoreleasepool {
            if (!box.said) box.said = box.object ? @"there" : @"gone";
        }
    } @catch (NSException *e) {
        box.said = [@"raised " stringByAppendingString:e.name];
    }
    [s_boxes addObject:box];
}

DP_CASE(fw_kept, behaviour) {
    s_boxes = [[NSMutableArray alloc] init];
    NSBundle *bundle = [NSBundle mainBundle];
    static UILabel *label;
    static UIButton *button;
    static UIView *view;
    static UIViewController *controller;
    label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 100, 20)];
    label.text = [NSString stringWithFormat:@"a label's text, %d words of it", 6];
    label.font = [UIFont boldSystemFontOfSize:19];
    label.textColor = [UIColor colorWithRed:0.25f green:0.5f blue:0.75f alpha:1];
    button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setTitle:[NSString stringWithFormat:@"a button's title, %d words", 5] forState:UIControlStateNormal];
    view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 100, 100)];
    view.backgroundColor = [UIColor colorWithRed:0.75f green:0.5f blue:0.25f alpha:1];
    [view addSubview:label];
    controller = [[UIViewController alloc] init];
    controller.title = [NSString stringWithFormat:@"a controller's title, %d words", 5];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:[NSArray arrayWithObjects:@"one", @"two", nil] forKey:@"fw.kept"];

#define KEPT(name, ...) FWKept(@name, ^id { return __VA_ARGS__; })
    KEPT("UIFont.system", [UIFont systemFontOfSize:17]);
    KEPT("UIFont.bold", [UIFont boldSystemFontOfSize:23]);
    KEPT("UIFont.name", [UIFont fontWithName:@"Helvetica" size:13]);
    KEPT("UIFont.fontName", [[UIFont fontWithName:@"Helvetica" size:13] fontName]);
    KEPT("UIFont.familyNames", [UIFont familyNames]);
    KEPT("UIColor.white", [UIColor whiteColor]);
    KEPT("UIColor.red", [UIColor redColor]);
    KEPT("UIColor.clear", [UIColor clearColor]);
    KEPT("UIColor.lightText", [UIColor lightTextColor]);
    KEPT("UIColor.group", [UIColor groupTableViewBackgroundColor]);
    KEPT("UIColor.made", [UIColor colorWithRed:0.1f green:0.2f blue:0.3f alpha:1]);
    KEPT("UIImage.named", [UIImage imageNamed:@"Default.png"]);
    KEPT("UIImage.file", [UIImage imageWithContentsOfFile:[bundle pathForResource:@"Default" ofType:@"png"]]);
    KEPT("NSBundle.bundlePath", [bundle bundlePath]);
    KEPT("NSBundle.resourcePath", [bundle resourcePath]);
    KEPT("NSBundle.executablePath", [bundle executablePath]);
    KEPT("NSBundle.bundleIdentifier", [bundle bundleIdentifier]);
    KEPT("NSBundle.infoDictionary", [bundle infoDictionary]);
    KEPT("NSBundle.infoValue", [bundle objectForInfoDictionaryKey:@"CFBundleIdentifier"]);
    KEPT("NSBundle.localizedInfo", [bundle localizedInfoDictionary]);
    KEPT("NSBundle.bundleURL", [bundle bundleURL]);
    KEPT("NSBundle.pathForResource", [bundle pathForResource:@"Default" ofType:@"png"]);
    KEPT("NSBundle.localizations", [bundle localizations]);
    KEPT("NSBundle.preferredLocalizations", [bundle preferredLocalizations]);
    KEPT("NSBundle.path", [NSBundle bundleWithPath:[bundle bundlePath]]);
    KEPT("NSBundle.framework", [NSBundle bundleForClass:[UIView class]]);
    KEPT("UIDevice.name", [[UIDevice currentDevice] name]);
    KEPT("UIDevice.model", [[UIDevice currentDevice] model]);
    KEPT("UIDevice.localizedModel", [[UIDevice currentDevice] localizedModel]);
    KEPT("UIDevice.systemName", [[UIDevice currentDevice] systemName]);
    KEPT("UIDevice.systemVersion", [[UIDevice currentDevice] systemVersion]);
    KEPT("UIScreen.main", [UIScreen mainScreen]);
    KEPT("UIScreen.currentMode", [[UIScreen mainScreen] currentMode]);
    KEPT("UIScreen.screens", [UIScreen screens]);
    KEPT("UIApplication.windows", [[UIApplication sharedApplication] windows]);
    KEPT("UIPasteboard.general", [UIPasteboard generalPasteboard]);
    KEPT("NSLocale.current", [NSLocale currentLocale]);
    KEPT("NSLocale.system", [NSLocale systemLocale]);
    KEPT("NSLocale.languages", [NSLocale preferredLanguages]);
    KEPT("NSLocale.identifier", [[NSLocale currentLocale] localeIdentifier]);
    KEPT("NSTimeZone.local", [NSTimeZone localTimeZone]);
    KEPT("NSTimeZone.system", [NSTimeZone systemTimeZone]);
    KEPT("NSTimeZone.default", [NSTimeZone defaultTimeZone]);
    KEPT("NSTimeZone.name", [NSTimeZone timeZoneWithName:@"Europe/Paris"]);
    KEPT("NSCalendar.current", [NSCalendar currentCalendar]);
    KEPT("NSHomeDirectory", NSHomeDirectory());
    KEPT("NSTemporaryDirectory", NSTemporaryDirectory());
    KEPT("NSSearchPath", [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject]);
    KEPT("NSUserDefaults.object", [defaults objectForKey:@"fw.kept"]);
    KEPT("NSUserDefaults.languages", [defaults objectForKey:@"AppleLanguages"]);
    KEPT("NSProcessInfo.name", [[NSProcessInfo processInfo] processName]);
    KEPT("NSProcessInfo.arguments", [[NSProcessInfo processInfo] arguments]);
    KEPT("NSProcessInfo.environment", [[NSProcessInfo processInfo] environment]);
    KEPT("NSProcessInfo.version", [[NSProcessInfo processInfo] operatingSystemVersionString]);
    KEPT("NSFileManager.default", [NSFileManager defaultManager]);
    KEPT("NSNotificationCenter.default", [NSNotificationCenter defaultCenter]);
    KEPT("NSRunLoop.current", [NSRunLoop currentRunLoop]);
    KEPT("NSThread.current", [NSThread currentThread]);
    KEPT("NSCharacterSet.whitespace", [NSCharacterSet whitespaceCharacterSet]);
    KEPT("NSCharacterSet.digits", [NSCharacterSet decimalDigitCharacterSet]);
    KEPT("NSCharacterSet.of", [NSCharacterSet characterSetWithCharactersInString:@"abc"]);
    KEPT("NSURLCache.shared", [NSURLCache sharedURLCache]);
    KEPT("NSHTTPCookieStorage.shared", [NSHTTPCookieStorage sharedHTTPCookieStorage]);
    KEPT("UILabel.text", label.text);
    KEPT("UILabel.font", label.font);
    KEPT("UILabel.textColor", label.textColor);
    KEPT("UILabel.shadowColor", label.shadowColor);
    KEPT("UIButton.titleLabel", button.titleLabel);
    KEPT("UIButton.currentTitle", button.currentTitle);
    KEPT("UIButton.titleForState", [button titleForState:UIControlStateNormal]);
    KEPT("UIView.layer", view.layer);
    KEPT("UIView.backgroundColor", view.backgroundColor);
    KEPT("UIView.subviews", view.subviews);
    KEPT("CALayer.sublayers", view.layer.sublayers);
    KEPT("UIViewController.title", controller.title);
    KEPT("UIViewController.navigationItem", controller.navigationItem);
    KEPT("UIViewController.view", controller.view);
#undef KEPT
    DPAfter(c, 1, ^{
        for (FWKeptBox *box in s_boxes) {
            @autoreleasepool {
                NSString *said = box.said;
                id first = box.object;
                if ([said isEqualToString:@"there"] && !first) said = @"there, gone a second later";
                if (first)
                    said = [said stringByAppendingString:box.ask() == first ? @", and answered again"
                                                                             : @", and not what is answered next"];
                DPReport(c, [@"fw.kept." stringByAppendingString:box.name].UTF8String, YES, nil, DPJStr(said));
            }
        }
        [defaults removeObjectForKey:@"fw.kept"];
        s_boxes = nil;
    });
}
