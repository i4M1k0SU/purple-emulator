// A library's page over a landscape game: a controller's view in a plain view the library has
// turned itself, by the status bar's orientation, and put into the game's window (device).
//   fw.beside.in, .after, .plain, .straight, .again
//                 what the library's controller and the game's are asked and told, and how the plain
//                 view and the page's stand: as the view goes in, a second later, as the plain
//                 view is taken out. in: a navigation controller of the library's own class, its
//                 view in the plain one first. after: the plain view in the window first. plain: a
//                 controller by itself. straight: that one's view in the window, turned itself.
//                 again: as in, and the plain view turned once more a second later
// To be asked of a build for an SDK before iOS 6, one name a launch.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSMutableArray *s_heard, *s_said;
static UIWindow *s_window;

static NSString *standing(UIView *v) {
    const CGAffineTransform t = v.transform;
    return [NSString stringWithFormat:@"%gx%g [%.0f %.0f %.0f %.0f]", v.bounds.size.width, v.bounds.size.height,
                                      t.a, t.b, t.c, t.d];
}

#define DP_HEARS(who)                                                                               \
    -(BOOL)shouldAutorotateToInterfaceOrientation : (UIInterfaceOrientation)o {                     \
        [s_heard addObject:[NSString stringWithFormat:@who " asked %ld", (long)o]];                 \
        return UIInterfaceOrientationIsLandscape(o);                                                \
    }                                                                                               \
    -(void)willRotateToInterfaceOrientation : (UIInterfaceOrientation)o duration : (NSTimeInterval)d { \
        [s_heard addObject:[NSString stringWithFormat:@who " will %ld", (long)o]];                  \
    }                                                                                               \
    -(void)didRotateFromInterfaceOrientation : (UIInterfaceOrientation)o {                          \
        [s_heard addObject:[NSString stringWithFormat:@who " did %ld", (long)o]];                   \
    }

@interface DPBesideGame : UIViewController
@end
@implementation DPBesideGame
DP_HEARS("game")
@end
@interface DPBesideNav : UINavigationController
@end
@implementation DPBesideNav
DP_HEARS("library")
@end
@interface DPBesidePlain : UIViewController
@end
@implementation DPBesidePlain
DP_HEARS("library")
@end

static UIView *s_plain;
static UIViewController *s_library;

static void note(NSString *when) {
    NSString *heard = [s_heard componentsJoinedByString:@", "];
    [s_heard removeAllObjects];
    const CGPoint at = [s_library.view convertPoint:CGPointMake(10, 20) toView:nil];
    [s_said addObject:DPJObject(when, DPJStr([NSString stringWithFormat:@"bar %ld, window %@, plain %@, page %@ %ld, its 10,20 at %.0f,%.0f, heard (%@)",
                                                       (long)[UIApplication sharedApplication].statusBarOrientation,
                                                       standing(s_window), s_plain ? standing(s_plain) : @"none",
                                                       standing(s_library.view), (long)s_library.interfaceOrientation, at.x, at.y, heard]), nil)];
}

static void turnedByItself(UIView *v) {
    const CGSize s = s_window.bounds.size;
    const CGFloat across = MAX(s.width, s.height), down = MIN(s.width, s.height);
    const UIInterfaceOrientation o = [UIApplication sharedApplication].statusBarOrientation;
    v.transform = CGAffineTransformIdentity;
    v.bounds = CGRectMake(0, 0, across, down);
    v.center = CGPointMake(s.width / 2, s.height / 2);
    if (UIInterfaceOrientationIsLandscape(o))
        v.transform = CGAffineTransformMakeRotation(o == UIInterfaceOrientationLandscapeRight ? M_PI_2 : -M_PI_2);
}

static void game(void) {
    s_heard = [NSMutableArray new];
    s_said = [NSMutableArray new];
    static UIViewController *game;
    game = [DPBesideGame new];
    s_window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    [s_window addSubview:game.view];
    [s_window makeKeyAndVisible];
}

DP_LAUNCH_CASE(fw_beside_in_made, device) { game(); }
DP_LAUNCH_CASE(fw_beside_after_made, device) { game(); }
DP_LAUNCH_CASE(fw_beside_plain_made, device) { game(); }
DP_LAUNCH_CASE(fw_beside_straight_made, device) { game(); }
DP_LAUNCH_CASE(fw_beside_again_made, device) { game(); }

static void beside(DPCase *c, const char *name, int kind) {
    if (!s_window) {
        DPSkip(c, name, "no window of this launch's");
        return;
    }
    DPAfter(c, 1.5, ^{
        [s_heard removeAllObjects];
        UIViewController *const page = [UIViewController new];
        page.view.backgroundColor = [UIColor blueColor];
        s_library = kind == 2 || kind == 3 ? [DPBesidePlain new] : [[DPBesideNav alloc] initWithRootViewController:page];
        if (kind == 3) {
            turnedByItself(s_library.view);
            [s_window addSubview:s_library.view];
        } else {
            s_plain = [[UIView alloc] initWithFrame:CGRectZero];
            turnedByItself(s_plain);
            s_library.view.frame = s_plain.bounds;
            if (kind == 1) [s_window addSubview:s_plain];
            [s_plain addSubview:s_library.view];
            if (kind != 1) [s_window addSubview:s_plain];
        }
        note(@"in");
    });
    if (kind == 4) {
        DPAfter(c, 2.4, ^{
            turnedByItself(s_plain);
            note(@"again");
        });
    }
    DPAfter(c, 3.0, ^{
        note(@"later");
        [kind == 3 ? s_library.view : s_plain removeFromSuperview];
        note(@"out");
        DPReport(c, name, YES, nil, DPJArray(s_said));
        s_window.hidden = YES;
        s_window = nil;
    });
}

DP_CASE(fw_beside_in, device) { beside(c, "fw.beside.in", 0); }
DP_CASE(fw_beside_after, device) { beside(c, "fw.beside.after", 1); }
DP_CASE(fw_beside_plain, device) { beside(c, "fw.beside.plain", 2); }
DP_CASE(fw_beside_straight, device) { beside(c, "fw.beside.straight", 3); }
DP_CASE(fw_beside_again, device) { beside(c, "fw.beside.again", 4); }
