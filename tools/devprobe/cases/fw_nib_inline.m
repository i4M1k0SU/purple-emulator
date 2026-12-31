// The size of a view archived with its controller in one nib, which a library
// that keeps a nib for each page reads with -loadNibNamed:owner:options:
// (device). fw_nib_view.m has the view a controller loads from a nib of its own.
//
// FWNibInline.nib holds four controllers and their views: 480x320 and 320x460
// flexible both ways, 480x320 with its sides fixed, and 480x320 whose
// controller has "Resize View From NIB" off.
//   fw.nib.inline.screen         the screen's bounds and application frame and
//                                the status bar's orientation at that moment
//   fw.nib.inline.<view>.coder   the view as [super initWithCoder:] returns
//   fw.nib.inline.<view>.awake   ...as -awakeFromNib finds it
//   fw.nib.inline.<view>.loaded  ...as -viewDidLoad does
//   fw.nib.inline.<view>.read    ...once the nib is read
//   fw.nib.inline.<view>.inside  ...in a view of 480x320, turned a quarter for a
//                                landscape game, a turn of the run loop later

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableDictionary *inlineRow;

static NSString *inlineFrame(UIView *v) {
    const CGRect f = v.frame;
    return [NSString stringWithFormat:@"%g,%g %gx%g", f.origin.x, f.origin.y, f.size.width, f.size.height];
}

@interface FWNibInlineController : UIViewController
@end
@implementation FWNibInlineController
- (void)note:(NSString *)when {
    UIView *const v = self.view;
    NSString *const which = v.tag == 1 ? @"side" : v.tag == 2 ? @"phone" : v.tag == 3 ? @"fixed" : @"off";
    inlineRow[[NSString stringWithFormat:@"%@.%@", which, when]] = inlineFrame(v);
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) [self note:@"coder"];
    return self;
}
- (void)awakeFromNib {
    [super awakeFromNib];
    [self note:@"awake"];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    [self note:@"loaded"];
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return YES;
}
@end

DP_CASE(fw_nib_inline, device) {
    inlineRow = [NSMutableDictionary dictionary];
    UIScreen *const s = [UIScreen mainScreen];
    const CGRect a = s.applicationFrame;
    DPReport(c, "fw.nib.inline.screen", YES, nil,
             DPJStr([NSString stringWithFormat:@"%gx%g, %g,%g %gx%g, %ld", s.bounds.size.width, s.bounds.size.height,
                                               a.origin.x, a.origin.y, a.size.width, a.size.height,
                                               (long)[UIApplication sharedApplication].statusBarOrientation]));
    NSArray *const made = [[NSBundle mainBundle] loadNibNamed:@"FWNibInline" owner:nil options:nil];
    static NSMutableArray *kept;
    kept = [NSMutableArray array];
    for (FWNibInlineController *v in made) {
        if (![v isKindOfClass:[FWNibInlineController class]]) continue;
        [v note:@"read"];
        UIWindow *const w = [[UIWindow alloc] initWithFrame:s.bounds];
        UIView *const page = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 480, 320)];
        page.transform = CGAffineTransformMakeRotation(M_PI_2);
        page.center = CGPointMake(160, 240);
        [page addSubview:v.view];
        [w addSubview:page];
        w.hidden = NO;
        [kept addObject:v];
        [kept addObject:w];
    }
    DPAfter(c, 1, ^{
        for (id v in kept) {
            if ([v isKindOfClass:[UIWindow class]]) ((UIWindow *)v).hidden = YES;
            else [(FWNibInlineController *)v note:@"inside"];
        }
        for (NSString *what in [inlineRow.allKeys sortedArrayUsingSelector:@selector(compare:)])
            DPReport(c, [@"fw.nib.inline." stringByAppendingString:what].UTF8String, YES, nil, DPJStr(inlineRow[what]));
    });
}
