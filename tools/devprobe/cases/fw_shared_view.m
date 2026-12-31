// One view given to two controllers, one after the other, and put into the
// window as the app launches (device): which of the two UIKit asks about the
// orientation and tells of the turn, and how the view lies two seconds later.
//   fw.shared.view.both       both accept the landscapes
//   fw.shared.view.earlier    the earlier one alone does, and the later refuses
//   fw.shared.view.later      the later one alone does
//   fw.shared.view.plain      the later one has no opinion
//   fw.shared.view.after      both accept, and the later one is given the view
//                             when it is in the window already
//   fw.shared.view.back       both accept, and the earlier one is given it once
//                             more after the later
// "raise" is what the second -setView: raised; "keeps" whether the earlier one
// still answers with the view; "next" whose next responder it is.
// UIKit turns an app's first window alone, so each is a launch of its own, asked
// for by name. They say something in a bundle linked before iOS 6 whose
// Info.plist names no orientation, or the landscapes.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPSharedController : UIViewController
@property (nonatomic) unsigned accepts;
@property (nonatomic, strong) NSMutableArray *told;
@end
@implementation DPSharedController
- (void)note:(NSString *)what {
    if (!self.told) self.told = [NSMutableArray array];
    if (![self.told containsObject:what]) [self.told addObject:what];
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    [self note:@"asked"];
    return (self.accepts & (1u << o)) != 0;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [self note:[NSString stringWithFormat:@"will %d", (int)o]];
    [super willRotateToInterfaceOrientation:o duration:d];
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    [self note:[NSString stringWithFormat:@"animates %d", (int)o]];
    [super willAnimateRotationToInterfaceOrientation:o duration:d];
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    [self note:[NSString stringWithFormat:@"did from %d", (int)o]];
    [super didRotateFromInterfaceOrientation:o];
}
- (void)viewWillAppear:(BOOL)animated {
    [self note:@"appears"];
    [super viewWillAppear:animated];
}
@end

// No opinion of its own.
@interface DPSharedPlain : UIViewController
@end
@implementation DPSharedPlain
@end

static const char *sharedName;
static UIWindow *sharedWindow;
static UIView *sharedView;
static DPSharedController *sharedEarlier;
static UIViewController *sharedLater;
static NSString *sharedRaise;
static const unsigned kBoth = 1u << UIInterfaceOrientationLandscapeRight | 1u << UIInterfaceOrientationLandscapeLeft;

static DPSharedController *accepting(unsigned accepts) {
    DPSharedController *vc = [DPSharedController new];
    vc.accepts = accepts;
    return vc;
}

enum { kBefore, kAfter, kBack };
static void make(const char *name, unsigned earlier, UIViewController *later, int when) {
    if (sharedName) return;
    sharedName = name;
    sharedWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    sharedView = [[UIView alloc] initWithFrame:sharedWindow.bounds];
    sharedEarlier = accepting(earlier);
    sharedLater = later;
    sharedEarlier.view = sharedView;
    if (when == kAfter) [sharedWindow addSubview:sharedEarlier.view];
    @try {
        later.view = sharedView;
        if (when == kBack) sharedEarlier.view = sharedView;
    } @catch (NSException *e) {
        sharedRaise = e.name;
    }
    // The earlier one is asked for it, as the application's delegate does that
    // made the earlier one itself.
    if (when != kAfter) [sharedWindow addSubview:sharedEarlier.view];
    [sharedWindow makeKeyAndVisible];
}

DP_LAUNCH_CASE(fw_shared_view_both_made, device) { make("fw.shared.view.both", kBoth, accepting(kBoth), kBefore); }
DP_LAUNCH_CASE(fw_shared_view_earlier_made, device) { make("fw.shared.view.earlier", kBoth, accepting(1u << UIInterfaceOrientationPortrait), kBefore); }
DP_LAUNCH_CASE(fw_shared_view_later_made, device) { make("fw.shared.view.later", 1u << UIInterfaceOrientationPortrait, accepting(kBoth), kBefore); }
DP_LAUNCH_CASE(fw_shared_view_plain_made, device) { make("fw.shared.view.plain", kBoth, [DPSharedPlain new], kBefore); }
DP_LAUNCH_CASE(fw_shared_view_after_made, device) { make("fw.shared.view.after", kBoth, accepting(kBoth), kAfter); }
DP_LAUNCH_CASE(fw_shared_view_back_made, device) { make("fw.shared.view.back", kBoth, accepting(kBoth), kBack); }

static NSString *whose(id responder) {
    return responder == sharedEarlier ? @"the earlier" : responder == sharedLater ? @"the later" : NSStringFromClass([responder class]) ?: @"";
}

static NSString *toldTo(UIViewController *vc) {
    if (![vc isKindOfClass:[DPSharedController class]]) return @"";
    return [((DPSharedController *)vc).told componentsJoinedByString:@", "] ?: @"nothing";
}

static void report(DPCase *c, const char *name) {
    if (!sharedName || strcmp(sharedName, name)) {
        DPSkip(c, name, "another of these made this launch's window");
        return;
    }
    DPAfter(c, 2, ^{
        const CGAffineTransform t = sharedView.transform;
        NSString *view = [NSString stringWithFormat:@"%gx%g [%g %g %g %g]", sharedView.bounds.size.width, sharedView.bounds.size.height,
                                                    round(t.a), round(t.b), round(t.c), round(t.d)];
        DPReport(c, name, YES, nil,
                 DPJObject(@"earlier", DPJStr(toldTo(sharedEarlier)), @"later", DPJStr(toldTo(sharedLater)), @"view", DPJStr(view),
                           @"raise", DPJStr(sharedRaise ?: @""), @"keeps", DPJBool([sharedEarlier isViewLoaded] && sharedEarlier.view == sharedView), @"next",
                           DPJStr(whose(sharedView.nextResponder)), @"interface",
                           @([UIApplication sharedApplication].statusBarOrientation), nil));
        sharedWindow.hidden = YES;
    });
}

DP_CASE(fw_shared_view_both, device) { report(c, "fw.shared.view.both"); }
DP_CASE(fw_shared_view_earlier, device) { report(c, "fw.shared.view.earlier"); }
DP_CASE(fw_shared_view_later, device) { report(c, "fw.shared.view.later"); }
DP_CASE(fw_shared_view_plain, device) { report(c, "fw.shared.view.plain"); }
DP_CASE(fw_shared_view_after, device) { report(c, "fw.shared.view.after"); }
DP_CASE(fw_shared_view_back, device) { report(c, "fw.shared.view.back"); }
