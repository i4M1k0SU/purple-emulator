// When a view that is taken out of its window and released is gone: as its
// last -release returns, as the pool around it is drained, or a turn later.
//
// A program of these years could count on the first. One kept its only such
// view in a variable its -dealloc set to nil, and put the next one in the
// variable right after the release: a -dealloc of a turn later took the new
// one out, and it stayed over the window for good. The counts are the case's
// own, by messages ARC does not see. Lines fw.ends.<what was done>.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"
#import "fw_common.h"

static void *s_watched;
static NSString *s_gone;   // where the watched object went, once it has
static NSString *s_stage;  // where the case is

static void FWGoing(void *object) {
    if (object == s_watched && !s_gone) s_gone = s_stage;
}

static void FWRelease(void *o) { ((void (*)(void *, SEL))objc_msgSend)(o, sel_registerName("release")); }

#define FWVIEW(name, super) \
    @interface name : super \
    @end \
    @implementation name \
    -(void)dealloc { FWGoing((__bridge void *)self); } \
    @end
FWVIEW(FWEndsPlain, UIView)
FWVIEW(FWEndsLabel, UILabel)
FWVIEW(FWEndsImage, UIImageView)
FWVIEW(FWEndsControl, UIControl)
FWVIEW(FWEndsScroll, UIScrollView)
FWVIEW(FWEndsField, UITextField)
FWVIEW(FWEndsBar, UIToolbar)
FWVIEW(FWEndsSpinner, UIActivityIndicatorView)
FWVIEW(FWEndsLayer, CALayer)

// One that lays itself out by its parent, as an overlay does.
@interface FWEndsLaid : UIView
@end
@implementation FWEndsLaid
- (void)layoutSubviews {
    self.frame = self.superview.bounds;
}
- (void)dealloc {
    FWGoing((__bridge void *)self);
}
@end

@interface FWEndsDrawn : UIView
@end
@implementation FWEndsDrawn
- (void)drawRect:(CGRect)r {
    [[UIColor grayColor] set];
    UIRectFill(r);
}
- (void)dealloc {
    FWGoing((__bridge void *)self);
}
@end

@interface FWEndsController : UIViewController
@end
@implementation FWEndsController
- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
}
- (void)dealloc {
    FWGoing((__bridge void *)self);
}
@end

// A question: `make` puts it up and answers the watched object, the count of
// its -alloc still the case's; `end` takes it down, a turn or more later (or
// at once), and that count is given back after it.
static void FWTakeDown(DPCase *c, NSString *name, UIWindow *w, void (^end)(UIWindow *, void *)) {
    @try {
        @autoreleasepool {
            s_stage = @"as it was taken down";
            end(w, s_watched);
            s_stage = @"at its release";
            if (!s_gone) FWRelease(s_watched);
            s_stage = @"at the pool";
        }
    } @catch (NSException *e) {
        s_gone = [@"raised " stringByAppendingString:e.name];
    }
    s_stage = @"a turn later";
    DPAfter(c, 0.2, ^{
        DPReport(c, [@"fw.ends." stringByAppendingString:name].UTF8String, YES, nil, DPJStr(s_gone ?: @"not yet"));
    });
}

static void FWAsk(DPCase *c, UIWindow *w, NSArray *names, NSArray *makes, NSArray *ends, NSSet *atOnce, NSUInteger i) {
    if (i == names.count) return;
    s_watched = NULL;
    s_gone = nil;
    s_stage = @"before it was taken down";
    @autoreleasepool {
        s_watched = ((void *(^)(UIWindow *))makes[i])(w);
        if ([atOnce containsObject:names[i]]) FWTakeDown(c, names[i], w, ends[i]);
    }
    DPAfter(c, 0.25, ^{
        if (![atOnce containsObject:names[i]]) FWTakeDown(c, names[i], w, ends[i]);
    });
    DPAfter(c, 0.55, ^{
        FWAsk(c, w, names, makes, ends, atOnce, i + 1);
    });
}

#define OWNED(object) ((void *)CFBridgingRetain(object))
#define THEVIEW(p) ((__bridge UIView *)(p))

DP_CASE(fw_view_ends, behaviour) {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    NSMutableArray *names = [NSMutableArray array], *makes = [NSMutableArray array], *ends = [NSMutableArray array];
    NSMutableSet *atOnce = [NSMutableSet set];
    void (^ask)(NSString *, void * (^)(UIWindow *), void (^)(UIWindow *, void *)) =
        ^(NSString *name, void * (^make)(UIWindow *), void (^end)(UIWindow *, void *)) {
            [names addObject:name];
            [makes addObject:[make copy]];
            [ends addObject:[end copy]];
        };
    const CGRect box = CGRectMake(20, 60, 40, 40);
    void (^removed)(UIWindow *, void *) = ^(UIWindow *w, void *v) { [THEVIEW(v) removeFromSuperview]; };

    NSArray *classes = @[ [FWEndsPlain class], [FWEndsLabel class], [FWEndsImage class], [FWEndsControl class],
                          [FWEndsScroll class], [FWEndsField class], [FWEndsBar class], [FWEndsSpinner class],
                          [FWEndsLaid class], [FWEndsDrawn class] ];
    for (Class k in classes) {
        NSString *of = [NSStringFromClass(k) substringFromIndex:6].lowercaseString;
        ask([@"window." stringByAppendingString:of], ^void *(UIWindow *w) {
            UIView *v = [[k alloc] initWithFrame:box];
            [w addSubview:v];
            return OWNED(v);
        }, removed);
    }
    for (NSString *how in @[ @"plain", @"laid" ]) {
        NSString *once = [@"at-once." stringByAppendingString:how];
        [atOnce addObject:once];
        Class k = [how isEqual:@"laid"] ? [FWEndsLaid class] : [FWEndsPlain class];
        ask(once, ^void *(UIWindow *w) {
            UIView *v = [[k alloc] initWithFrame:box];
            [w addSubview:v];
            return OWNED(v);
        }, removed);
        ask([@"in-a-view." stringByAppendingString:how], ^void *(UIWindow *w) {
            UIView *v = [[k alloc] initWithFrame:box], *p = [[UIView alloc] initWithFrame:box];
            [p addSubview:v];
            [w addSubview:p];
            return OWNED(v);
        }, ^(UIWindow *w, void *v) {
            UIView *p = THEVIEW(v).superview;
            [THEVIEW(v) removeFromSuperview];
            [p removeFromSuperview];
        });
        // An overlay in the view of a controller of its own, with a spinner.
        ask([@"in-a-controller." stringByAppendingString:how], ^void *(UIWindow *w) {
            static UIViewController *holder;
            holder = [[FWEndsController alloc] init];
            [w addSubview:holder.view];
            UIView *v = [[k alloc] initWithFrame:box];
            [holder.view addSubview:v];
            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
            [spinner startAnimating];
            UIView *border = [[UIView alloc] initWithFrame:CGRectZero];
            [v addSubview:border];
            [border addSubview:spinner];
            return OWNED(v);
        }, ^(UIWindow *w, void *v) {
            UIView *p = THEVIEW(v).superview;
            [THEVIEW(v) removeFromSuperview];
            [p removeFromSuperview];
        });
    }
    ask(@"never-shown", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsPlain alloc] initWithFrame:box];
        static UIView *parent;
        parent = [[UIView alloc] initWithFrame:box];
        [parent addSubview:v];
        return OWNED(v);
    }, removed);
    ask(@"layout-pending", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsLaid alloc] initWithFrame:box];
        [w addSubview:v];
        return OWNED(v);
    }, ^(UIWindow *w, void *v) {
        [THEVIEW(v) setNeedsLayout];
        [THEVIEW(v) removeFromSuperview];
    });
    ask(@"display-pending", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsDrawn alloc] initWithFrame:box];
        [w addSubview:v];
        return OWNED(v);
    }, ^(UIWindow *w, void *v) {
        [THEVIEW(v) setNeedsDisplay];
        [THEVIEW(v) removeFromSuperview];
    });
    ask(@"animated-before", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsPlain alloc] initWithFrame:box];
        [w addSubview:v];
        [UIView beginAnimations:nil context:NULL];
        [UIView setAnimationDuration:0.05];
        v.alpha = 0.5;
        [UIView commitAnimations];
        return OWNED(v);
    }, removed);
    ask(@"animating", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsPlain alloc] initWithFrame:box];
        [w addSubview:v];
        [UIView beginAnimations:nil context:NULL];
        [UIView setAnimationDuration:3];
        v.alpha = 0.5;
        [UIView commitAnimations];
        return OWNED(v);
    }, removed);
    ask(@"looked-up", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsPlain alloc] initWithFrame:box];
        v.tag = 4711;
        [w addSubview:v];
        return OWNED(v);
    }, ^(UIWindow *w, void *v) { [[w viewWithTag:4711] removeFromSuperview]; });
    ask(@"with-a-recogniser", ^void *(UIWindow *w) {
        UIView *v = [[FWEndsPlain alloc] initWithFrame:box];
        [v addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:v action:@selector(setNeedsLayout)]];
        [w addSubview:v];
        return OWNED(v);
    }, removed);
    ask(@"layer", ^void *(UIWindow *w) {
        CALayer *l = [[FWEndsLayer alloc] init];
        l.frame = box;
        [w.layer addSublayer:l];
        return OWNED(l);
    }, ^(UIWindow *w, void *l) { [(__bridge CALayer *)l removeFromSuperlayer]; });
    ask(@"controller", ^void *(UIWindow *w) {
        UIViewController *vc = [[FWEndsController alloc] init];
        [w addSubview:vc.view];
        return OWNED(vc);
    }, ^(UIWindow *w, void *vc) { [((__bridge UIViewController *)vc).view removeFromSuperview]; });

    FWAsk(c, window, names, makes, ends, atOnce, 0);
}
