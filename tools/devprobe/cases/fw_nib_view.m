// The size a controller's view out of its own nib has when the app first asks
// for it, and once it is in a window (device). A game reads it in
// -awakeFromNib, from the main nib and so before its launch callback, makes
// its framebuffer of it and turns the two sides round where it knows the view
// to be upright still.
//
// FWNibMain.nib archives a controller for each of four views: 768x1004 and
// 320x460 upright and 480x320 on its side, flexible both ways, and 1136x640
// with both sides fixed.
//   fw.nib.when            "main nib" where the bundle's Info.plist names
//                          FWNibMain as its NSMainNibFile, "case" where this
//                          case had to load it
//   fw.nib.screen          the screen's bounds and application frame and the
//                          status bar's orientation at that moment
//   fw.nib.<view>.awake    the view as -awakeFromNib finds it
//   fw.nib.<view>.launched ...as the launch callback does
//   fw.nib.<view>.root     ...as the root controller of a window that is shown
//   fw.nib.<view>.made     the view of a controller made in code, by
//                          -initWithNibName:bundle:, as it is loaded
//   fw.nib.<view>.super    the view of a controller out of the main nib whose
//                          class has a -loadView of its own, as its
//                          [super loadView] returns
//   fw.nib.<view>.own      ...as -view does
//   fw.nib.<view>.own.made ...of one made in code
//   fw.nib.<view>.names    the view of a controller whose archive names no nib
//                          and whose class answers -nibName itself
//   fw.nib.<view>.names.super
//                          ...and has a -loadView of its own that calls super
// The first two moments are the same where the case loaded the nib. What
// UIKit makes of them goes by the SDK the bundle was linked against and by the
// orientation its Info.plist starts it in.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableDictionary *nibRow;
static NSMutableArray *nibControllers;
static NSString *nibScreen;

static NSString *frameOf(UIView *v) {
    const CGRect f = v.frame;
    const CGSize b = v.bounds.size;
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%g,%g %gx%g bounds %gx%g [%.0f %.0f %.0f %.0f]", f.origin.x, f.origin.y,
                                      f.size.width, f.size.height, b.width, b.height, t.a, t.b, t.c, t.d];
}

@interface FWNibController : UIViewController
@end
@interface FWNibSuperController : UIViewController
@end
@implementation FWNibSuperController {
    BOOL _archived;
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) _archived = YES;
    return self;
}
- (void)loadView {
    [super loadView];
    if (_archived) nibRow[[self.nibName stringByAppendingString:@".super"]] = frameOf(self.view);
}
- (void)awakeFromNib {
    [super awakeFromNib];
    if (!nibRow) nibRow = [NSMutableDictionary dictionary];
    nibRow[[self.nibName stringByAppendingString:@".own"]] = frameOf(self.view);
    nibRow[[self.nibName stringByAppendingString:@".own.made"]] =
        frameOf([[FWNibSuperController alloc] initWithNibName:self.nibName bundle:nil].view);
}
@end
@interface FWNibNamingController : UIViewController
@end
@implementation FWNibNamingController
- (NSString *)nibName {
    return @"FWNibPhone";
}
- (NSString *)what {
    return @".names";
}
- (void)awakeFromNib {
    [super awakeFromNib];
    if (!nibRow) nibRow = [NSMutableDictionary dictionary];
    nibRow[[self.nibName stringByAppendingString:self.what]] = frameOf(self.view);
}
@end
@interface FWNibNamingSuperController : FWNibNamingController
@end
@implementation FWNibNamingSuperController
- (NSString *)what {
    return @".names.super";
}
- (void)loadView {
    [super loadView];
}
@end
// Made in code: nothing is written down as it wakes.
@interface FWNibMadeController : UIViewController
@end
@implementation FWNibMadeController
@end
@implementation FWNibController
- (void)awakeFromNib {
    [super awakeFromNib];
    if (!nibRow) nibRow = [NSMutableDictionary dictionary];
    if (!nibControllers) {
        nibControllers = [NSMutableArray array];
        UIScreen *s = [UIScreen mainScreen];
        const CGRect a = s.applicationFrame;
        nibScreen = [NSString stringWithFormat:@"%gx%g, %g,%g %gx%g, %ld", s.bounds.size.width, s.bounds.size.height,
                                               a.origin.x, a.origin.y, a.size.width, a.size.height,
                                               (long)[UIApplication sharedApplication].statusBarOrientation];
    }
    [nibControllers addObject:self];
    nibRow[[self.nibName stringByAppendingString:@".awake"]] = frameOf(self.view);
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == [UIApplication sharedApplication].statusBarOrientation;
}
@end

DP_LAUNCH_CASE(fw_nib_view_launched, device) {
    for (FWNibController *v in nibControllers)
        nibRow[[v.nibName stringByAppendingString:@".launched"]] = frameOf(v.view);
}

DP_CASE(fw_nib_view, device) {
    const BOOL fromTheLaunch = nibRow != nil;
    if (!nibRow &&
        ![[NSBundle mainBundle] loadNibNamed:@"FWNibMain" owner:[UIApplication sharedApplication] options:nil].count) {
        DPSkip(c, "fw.nib.when", "the bundle holds no FWNibMain.nib");
        return;
    }
    DPReport(c, "fw.nib.when", YES, nil, DPJStr(fromTheLaunch ? @"main nib" : @"case"));
    DPReport(c, "fw.nib.screen", YES, nil, DPJStr(nibScreen));
    for (FWNibController *v in nibControllers) {
        UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        w.rootViewController = v;
        w.hidden = NO;
        [w layoutIfNeeded];
        nibRow[[v.nibName stringByAppendingString:@".root"]] = frameOf(v.view);
        w.hidden = YES;
        w.rootViewController = nil;
        nibRow[[v.nibName stringByAppendingString:@".made"]] =
            frameOf([[FWNibMadeController alloc] initWithNibName:v.nibName bundle:nil].view);
    }
    for (NSString *what in [nibRow.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *name = [@"fw.nib." stringByAppendingString:[what substringFromIndex:@"FWNib".length].lowercaseString];
        DPReport(c, name.UTF8String, YES, nil, DPJStr(nibRow[what]));
    }
}
