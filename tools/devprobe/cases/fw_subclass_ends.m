// Whether what a UIKit object holds goes when it does, where the object is of
// a class of the program's own: a web view's scroll view, which goes with the
// engine behind it, and a search display controller's bar.
//
// Purple Emulator answers these classes with ones of its own, and takes an
// instance of a program's subclass apart itself. Lines fw.subclass.<which>,
// "it went" or "it was kept", for UIKit's own class beside the subclass.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "devprobe.h"
#import "fw_common.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@interface FWSubclassWeb : UIWebView
@end
@implementation FWSubclassWeb
@end

@interface FWSubclassSearch : UISearchDisplayController
@end
@implementation FWSubclassSearch
@end

// Held by what is watched, and by nothing else.
@interface FWSubclassMark : NSObject {
   @public
    NSMutableString *said;
}
@end
@implementation FWSubclassMark
- (void)dealloc {
    [said setString:@"it went"];
}
@end

static const char kMark = 0;

static NSMutableString *FWWatch(id object) {
    if (!object) return [NSMutableString stringWithString:@"nothing to watch"];
    FWSubclassMark *mark = [[FWSubclassMark alloc] init];
    mark->said = [NSMutableString stringWithString:@"it was kept"];
    objc_setAssociatedObject(object, &kMark, mark, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return mark->said;
}

DP_CASE(fw_subclass_ends, behaviour) {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    NSMutableDictionary *said = [NSMutableDictionary dictionary];
    NSMutableArray *shown = [NSMutableArray array];
    @autoreleasepool {
        for (Class k in @[ [UIWebView class], [FWSubclassWeb class] ]) {
            for (NSString *how in @[ @"", @".loaded" ]) {
                UIWebView *web = [[k alloc] initWithFrame:CGRectMake(20, 60, 100, 100)];
                [window addSubview:web];
                if (how.length) [web loadHTMLString:@"<p>a page</p>" baseURL:nil];
                said[[NSString stringWithFormat:@"web%@%@", k == [UIWebView class] ? @"" : @".subclass", how]] =
                    FWWatch(web.scrollView);
                [shown addObject:web];
            }
        }
        for (Class k in @[ [UISearchDisplayController class], [FWSubclassSearch class] ]) {
            UISearchBar *bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
            UIViewController *contents = [[UIViewController alloc] init];
            [shown addObject:[[k alloc] initWithSearchBar:bar contentsController:contents]];
            said[k == [UISearchDisplayController class] ? @"search" : @"search.subclass"] = FWWatch(bar);
        }
    }
    DPAfter(c, 1.5, ^{
        @autoreleasepool {
            for (id one in shown)
                if ([one isKindOfClass:[UIView class]]) [one removeFromSuperview];
            [shown removeAllObjects];
        }
        DPAfter(c, 2, ^{
            for (NSString *name in [said.allKeys sortedArrayUsingSelector:@selector(compare:)])
                DPReport(c, [@"fw.subclass." stringByAppendingString:name].UTF8String, YES, nil, DPJStr(said[name]));
        });
    });
}
