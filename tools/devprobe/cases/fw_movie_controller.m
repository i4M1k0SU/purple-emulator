// What the view of an MPMoviePlayerViewController is beside its player's, for an
// app that puts the one into its own window and takes the other out when the film
// is over: what holds what, what ground each has, and what of the app's window is
// seen again. Lines fw.movie_controller.<when>.

#import <UIKit/UIKit.h>
#include <dlfcn.h>

#import "fw_common.h"
#import "fw_film.h"

@interface NSObject (FWMovieController)
- (id)initWithContentURL:(NSURL *)url;
- (id)moviePlayer;
- (UIView *)backgroundView;
@end

static UIViewController *g_filmController;

static NSString *ground(UIView *v) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!v.backgroundColor) return @"none";
    if (![v.backgroundColor getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if (![v.backgroundColor getWhite:&w alpha:&a]) return @"?";
        r = g = b = w;
    }
    return [NSString stringWithFormat:@"%g %g %g %g", r, g, b, a];
}

static void holds(UIView *v, int depth, NSMutableArray *into) {
    [into addObject:DPJStr([NSString stringWithFormat:@"%@%@ %.0fx%.0f, ground %@%@%@", [@"" stringByPaddingToLength:depth withString:@"." startingAtIndex:0],
                                                      NSStringFromClass([v class]), v.frame.size.width, v.frame.size.height, ground(v),
                                                      v.hidden ? @", hidden" : @"", v.alpha != 1 ? @", see-through" : @""])];
    if (depth < 6)
        for (UIView *sub in v.subviews) holds(sub, depth + 1, into);
}

// The colour in the middle of the upper half of the window, as it is drawn.
static NSString *seen(UIWindow *w) {
    unsigned char px[4] = {0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef to = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextTranslateCTM(to, -w.bounds.size.width / 2, -w.bounds.size.height / 4);
    UIGraphicsPushContext(to);
    [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:YES];
    UIGraphicsPopContext();
    CGContextRelease(to);
    CGColorSpaceRelease(rgb);
    return [NSString stringWithFormat:@"%d %d %d", px[0], px[1], px[2]];
}

static void say(DPCase *c, NSString *when, UIWindow *own) {
    UIView *const film = [[g_filmController moviePlayer] view], *const view = g_filmController.view;
    NSMutableArray *all = [NSMutableArray array];
    for (UIView *v in own.subviews) holds(v, 0, all);
    DPReport(c, [@"fw.movie_controller." stringByAppendingString:when].UTF8String, YES, nil,
             DPJObject(@"player's view", DPJStr(film == view ? @"the controller's" : [film isDescendantOfView:view] ? @"in the controller's"
                                                                                      : film.superview ? @"elsewhere" : @"nowhere"),
                       @"controller's", DPJStr(view.superview == own ? @"in the window" : view.superview ? @"elsewhere" : @"nowhere"),
                       @"seen", DPJStr(seen(own)), @"window", [NSString stringWithFormat:@"[%@]", [all componentsJoinedByString:@","]], nil));
}

DP_CASE(fw_movie_controller, behaviour) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"controller.mp4"];
    [[NSData dataWithBytes:FWSilentFilm length:sizeof FWSilentFilm] writeToFile:path atomically:YES];
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    UIWindow *const own = [UIApplication sharedApplication].keyWindow;
    UIView *const below = [[UIView alloc] initWithFrame:own.bounds];
    below.backgroundColor = [UIColor redColor];
    [own addSubview:below];
    g_filmController = [[NSClassFromString(@"MPMoviePlayerViewController") alloc] initWithContentURL:[NSURL fileURLWithPath:path]];
    say(c, @"made", own);
    [own addSubview:g_filmController.view];
    DPAfter(c, 0.6, ^{
        say(c, @"placed", own);
        DPAfter(c, 2.5, ^{
            say(c, @"over", own);
            [[[g_filmController moviePlayer] view] removeFromSuperview];
            say(c, @"taken out", own);
            DPAfter(c, 1, ^{
                say(c, @"taken out, later", own);
                [g_filmController.view removeFromSuperview];
                [below removeFromSuperview];
                g_filmController = nil;
            });
        });
    });
}
