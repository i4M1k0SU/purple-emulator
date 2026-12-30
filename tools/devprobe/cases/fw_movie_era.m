// Where MPMoviePlayerController puts a film that is only told to -play, which is
// all there was before iPhone OS 3.2: whether it goes up in a window of its own,
// how that window and what is in it lie, and what the app's own window, its bar
// and its key window are meanwhile and afterwards. Run in a build of an SDK
// before 3.2 and of one after: the player goes by the SDK the app was linked
// against. Lines fw.era_movie.<scene>.<when>. And the same of a film that is
// started, stopped and let go of by a thread of the app's own, in a case by itself:
// fw.era_movie.thread.<when>.

#import <UIKit/UIKit.h>
#include <dlfcn.h>

#import "fw_common.h"
#import "fw_film.h"

@interface NSObject (FWEraMovie)
- (id)initWithContentURL:(NSURL *)url;
- (void)play;
- (void)stop;
- (UIView *)view;
- (void)setRepeatMode:(NSInteger)mode;
- (void)setMovieControlMode:(NSInteger)mode;
- (void)setOrientation:(NSInteger)orientation animated:(BOOL)animated;
- (BOOL)isFullscreen;
- (NSInteger)playbackState;
@end

static NSObject *g_eraMovie;

static NSString *lies(UIView *v) {
    const CGRect f = v.frame;
    const CGAffineTransform t = v.transform;
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@ %ld,%ld %ldx%ld", NSStringFromClass([v class]), lround(f.origin.x),
                                                          lround(f.origin.y), lround(f.size.width), lround(f.size.height)];
    if (!CGAffineTransformIsIdentity(t)) [s appendFormat:@" turned %ld %ld", lround(t.a), lround(t.b)];
    if (v.hidden) [s appendString:@" hidden"];
    if (v.alpha != 1) [s appendFormat:@" alpha %g", v.alpha];
    return s;
}

static void walk(UIView *v, int depth, NSMutableArray *into) {
    [into addObject:DPJStr([[@"" stringByPaddingToLength:depth withString:@"." startingAtIndex:0] stringByAppendingString:lies(v)])];
    if (depth < 7)
        for (UIView *sub in v.subviews) walk(sub, depth + 1, into);
}

static void sayWindows(DPCase *c, NSString *scene, NSString *when, UIWindow *own) {
    UIApplication *const app = [UIApplication sharedApplication];
    NSMutableArray *windows = [NSMutableArray array];
    for (UIWindow *w in app.windows) {
        if (w == own) {
            [windows addObject:DPJStr([NSString stringWithFormat:@"the app's%@", w == app.keyWindow ? @", key" : @""])];
            continue;
        }
        [windows addObject:DPJStr([NSString stringWithFormat:@"level %g%@", w.windowLevel, w == app.keyWindow ? @", key" : @""])];
        walk(w, 0, windows);
    }
    DPReport(c, [NSString stringWithFormat:@"fw.era_movie.%@.%@", scene, when].UTF8String, YES, nil,
             DPJObject(@"bar", DPJStr([NSString stringWithFormat:@"%ld%@", (long)app.statusBarOrientation, app.statusBarHidden ? @" hidden" : @""]),
                       @"player", DPJStr([NSString stringWithFormat:@"play %ld full %d", (long)[g_eraMovie playbackState],
                                                                    [g_eraMovie respondsToSelector:@selector(isFullscreen)] && [g_eraMovie isFullscreen]]),
                       @"windows", [NSString stringWithFormat:@"[%@]", [windows componentsJoinedByString:@","]], nil));
}

static void film(DPCase *c, NSString *scene, void (^before)(void), dispatch_block_t then) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"era.mp4"];
    [[NSData dataWithBytes:FWSilentFilm length:sizeof FWSilentFilm] writeToFile:path atomically:YES];
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    UIWindow *const own = [UIApplication sharedApplication].keyWindow;
    g_eraMovie = [[NSClassFromString(@"MPMoviePlayerController") alloc] initWithContentURL:[NSURL fileURLWithPath:path]];
    if ([g_eraMovie respondsToSelector:@selector(setRepeatMode:)]) [g_eraMovie setRepeatMode:1];
    if (before) before();
    [g_eraMovie play];
    DPAfter(c, 1.5, ^{
        sayWindows(c, scene, @"playing", own);
        [g_eraMovie stop];
        DPAfter(c, 1, ^{
            sayWindows(c, scene, @"stopped", own);
            g_eraMovie = nil;
            then();
        });
    });
}

DP_CASE(fw_movie_era, behaviour) {
    UIApplication *const app = [UIApplication sharedApplication];
    film(c, @"plain", nil, ^{
        film(c, @"bar hidden", ^{ [app setStatusBarHidden:YES]; }, ^{
            film(c, @"bar 3", ^{ [app setStatusBarOrientation:UIInterfaceOrientationLandscapeRight animated:NO]; }, ^{
                film(c, @"bar 4", ^{ [app setStatusBarOrientation:UIInterfaceOrientationLandscapeLeft animated:NO]; }, ^{
                    [app setStatusBarOrientation:UIInterfaceOrientationPortrait animated:NO];
                    DPReport(c, "fw.era_movie.orientation", YES, nil,
                             DPJInt([NSClassFromString(@"MPMoviePlayerController") instancesRespondToSelector:@selector(setOrientation:animated:)]));
                    film(c, @"told 1", ^{
                        if ([g_eraMovie respondsToSelector:@selector(setOrientation:animated:)]) [g_eraMovie setOrientation:1 animated:NO];
                    }, ^{
                        film(c, @"no controls", ^{ [g_eraMovie setMovieControlMode:2]; }, ^{
                            [app setStatusBarHidden:NO];
                        });
                    });
                });
            });
        });
    });
}

// As a game does whose loop is a thread of its own.
static void onAThread(dispatch_block_t act) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), act);
}

DP_CASE(fw_movie_era_thread, behaviour) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"era-thread.mp4"];
    [[NSData dataWithBytes:FWSilentFilm length:sizeof FWSilentFilm] writeToFile:path atomically:YES];
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    UIWindow *const own = [UIApplication sharedApplication].keyWindow;
    onAThread(^{
        g_eraMovie = [[NSClassFromString(@"MPMoviePlayerController") alloc] initWithContentURL:[NSURL fileURLWithPath:path]];
        if ([g_eraMovie respondsToSelector:@selector(setRepeatMode:)]) [g_eraMovie setRepeatMode:1];
        [g_eraMovie play];
    });
    DPAfter(c, 1.5, ^{
        sayWindows(c, @"thread", @"playing", own);
        onAThread(^{ [g_eraMovie stop]; });
        DPAfter(c, 1, ^{
            sayWindows(c, @"thread", @"stopped", own);
            onAThread(^{ [g_eraMovie play]; });
            DPAfter(c, 1, ^{
                sayWindows(c, @"thread", @"again", own);
                onAThread(^{ g_eraMovie = nil; });
                DPAfter(c, 1, ^{ sayWindows(c, @"thread", @"let go", own); });
            });
        });
    });
}
