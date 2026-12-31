// Which window is the app's key one as a film goes fullscreen and comes back:
// -[UIApplication keyWindow] and -windows at the call itself, at each of the
// player's notifications, once the film is up and once it is over. For a film in
// the app's own window, for one in a window the app makes for it and asks to be
// fullscreen before that window is shown, and for the same asked after; and what
// is left on the screen once the app shows the window it had noted as the key one
// again. Lines fw.film_windows.<scene>.<when>.

#import <UIKit/UIKit.h>
#include <dlfcn.h>

#import "fw_common.h"
#import "fw_film.h"

@interface NSObject (FWFilmWindows)
- (void)prepareToPlay;
- (NSUInteger)loadState;
- (id)initWithContentURL:(NSURL *)url;
- (void)play;
- (void)stop;
- (UIView *)view;
- (BOOL)isFullscreen;
- (void)setFullscreen:(BOOL)fullscreen animated:(BOOL)animated;
- (void)setControlStyle:(NSInteger)style;
@end

static NSObject *g_filmPlayer;
static UIWindow *g_filmsWindow, *g_appsWindow;
// Not kept, as a game of the era did not keep it.
static __weak UIWindow *g_noted;
static dispatch_block_t g_whenLoaded, g_whenOver;
static NSMutableArray *g_filmHeard;

static NSString *named(UIWindow *w) {
    if (!w) return @"none";
    if (w == g_appsWindow) return @"the app's";
    if (w == g_filmsWindow) return @"the film's";
    return [NSString stringWithFormat:@"%@ at %g", NSStringFromClass([w class]), w.windowLevel];
}

static NSString *listed(void) {
    NSMutableArray *all = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows)
        [all addObject:[named(w) stringByAppendingString:w.hidden ? @" (hidden)" : @""]];
    return [all componentsJoinedByString:@", "];
}

static NSString *holder(void) {
    UIView *const view = [g_filmPlayer view];
    if (!view.superview) return @"no view";
    return [NSString stringWithFormat:@"%@ in %@", NSStringFromClass([view.superview class]), named(view.window)];
}

static NSString *painted(UIView *v) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    UIColor *const colour = v.backgroundColor;
    NSString *ground = @"clear";
    if (colour && ![colour getRed:&r green:&g blue:&b alpha:&a]) [colour getWhite:&r alpha:&a];
    if (a > 0) ground = [NSString stringWithFormat:@"ground %g,%g,%g,%g", r, g, b, a];
    const CGAffineTransform t = v.transform;
    NSString *const turn =
        CGAffineTransformIsIdentity(t) ? @"" : [NSString stringWithFormat:@" turned %ld %ld", lround(t.a), lround(t.b)];
    return [NSString stringWithFormat:@"%@ %@ %@%@%@%@", NSStringFromClass([v class]), NSStringFromCGRect(v.frame), ground, turn,
                                      v.hidden ? @" hidden" : @"", v.userInteractionEnabled ? @"" : @" deaf"];
}

static void paintedIn(UIView *v, int depth, NSMutableArray *into) {
    [into addObject:DPJStr([[@"" stringByPaddingToLength:depth withString:@"." startingAtIndex:0] stringByAppendingString:painted(v)])];
    if (depth < 5)
        for (UIView *sub in v.subviews) paintedIn(sub, depth + 1, into);
}

// Which of the windows a finger on the middle of the screen reaches.
static NSString *reached(void) {
    for (UIWindow *w in [[UIApplication sharedApplication].windows reverseObjectEnumerator]) {
        const CGPoint middle = CGPointMake(CGRectGetMidX(w.bounds), CGRectGetMidY(w.bounds));
        UIView *const hit = w.hidden ? nil : [w hitTest:middle withEvent:nil];
        if (hit) return [NSString stringWithFormat:@"%@ in %@", NSStringFromClass([hit class]), named(w)];
    }
    return @"none";
}

@interface FWFilmWindowsEar : NSObject
@end
@implementation FWFilmWindowsEar
- (void)hear:(NSNotification *)note {
    if ([note.name hasPrefix:@"_"]) return;
    // Held here: it lets go of itself.
    const dispatch_block_t loaded = g_whenLoaded;
    if (loaded && [note.name rangeOfString:@"LoadState"].location != NSNotFound) loaded();
    if ([note.name isEqualToString:@"MPMoviePlayerPlaybackDidFinishNotification"] && g_whenOver) dispatch_async(dispatch_get_main_queue(), g_whenOver);
    if ([note.name rangeOfString:@"ullscreen"].location == NSNotFound && [note.name rangeOfString:@"Finish"].location == NSNotFound) return;
    [g_filmHeard addObject:DPJStr([NSString stringWithFormat:@"%@: key %@", note.name, named([UIApplication sharedApplication].keyWindow)])];
}
@end

static FWFilmWindowsEar *g_filmEar;

static void filmSays(DPCase *c, NSString *scene, NSString *when) {
    NSString *const heard = [NSString stringWithFormat:@"[%@]", [g_filmHeard componentsJoinedByString:@","]];
    [g_filmHeard removeAllObjects];
    DPReport(c, [NSString stringWithFormat:@"fw.film_windows.%@.%@", scene, when].UTF8String, YES, nil,
             DPJObject(@"key", DPJStr(named([UIApplication sharedApplication].keyWindow)), @"windows", DPJStr(listed()), @"full",
                       DPJBool([g_filmPlayer isFullscreen]), @"film", DPJStr(holder()), @"finger", DPJStr(reached()), @"heard", heard, nil));
}

static void sayTheNoted(DPCase *c, NSString *scene, NSString *when) {
    NSMutableArray *lines = [NSMutableArray array];
    if (g_noted && g_noted != g_appsWindow) paintedIn(g_noted, 0, lines);
    DPReport(c, [NSString stringWithFormat:@"fw.film_windows.%@.%@.noted", scene, when].UTF8String, YES, nil,
             [NSString stringWithFormat:@"[%@]", [lines componentsJoinedByString:@","]]);
}

static void filmScene(DPCase *c, NSString *scene, BOOL itsOwn, BOOL before, BOOL animated, dispatch_block_t then) {
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    NSString *const path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"windows.mp4"];
    [[NSData dataWithBytes:FWSilentFilm length:sizeof FWSilentFilm] writeToFile:path atomically:YES];
    if (!g_filmEar) g_filmEar = [FWFilmWindowsEar new];
    [[NSNotificationCenter defaultCenter] removeObserver:g_filmEar];
    g_filmHeard = [NSMutableArray array];
    if (!g_appsWindow) g_appsWindow = [UIApplication sharedApplication].keyWindow;
    g_filmPlayer = [[NSClassFromString(@"MPMoviePlayerController") alloc] initWithContentURL:[NSURL fileURLWithPath:path]];
    if (!g_filmPlayer) return;
    [[NSNotificationCenter defaultCenter] addObserver:g_filmEar selector:@selector(hear:) name:nil object:g_filmPlayer];
    [g_filmPlayer setControlStyle:0];
    UIView *const film = [g_filmPlayer view];
    if (itsOwn) {
        g_filmsWindow = [[UIWindow alloc] initWithFrame:g_appsWindow.frame];
        film.frame = g_filmsWindow.bounds;
        [g_filmsWindow addSubview:film];
    } else {
        film.frame = CGRectMake(20, 60, 192, 128);
        [g_appsWindow addSubview:film];
    }
    if (before) [g_filmPlayer setFullscreen:YES animated:animated];
    if (before) filmSays(c, scene, @"asked");
    g_noted = [UIApplication sharedApplication].keyWindow;
    if (itsOwn) [g_filmsWindow makeKeyAndVisible];
    if (itsOwn) filmSays(c, scene, @"shown");
    sayTheNoted(c, scene, @"asked");
    if (!before) [g_filmPlayer setFullscreen:YES animated:animated];
    if (!before) filmSays(c, scene, @"asked");
    [g_filmPlayer play];
    DPAfter(c, 0.7, ^{
        filmSays(c, scene, @"playing");
        DPAfter(c, 2.5, ^{
            filmSays(c, scene, @"over");
            [g_filmPlayer stop];
            filmSays(c, scene, @"stopped");
            [g_filmPlayer setFullscreen:NO animated:NO];
            filmSays(c, scene, @"left");
            // As a game does that noted the key window before it showed the film's.
            [film removeFromSuperview];
            if (itsOwn) [g_noted makeKeyAndVisible];
            g_filmsWindow.hidden = YES;
            g_filmsWindow = nil;
            filmSays(c, scene, @"back");
            sayTheNoted(c, scene, @"back");
            DPAfter(c, 1.2, ^{
                filmSays(c, scene, @"later");
                sayTheNoted(c, scene, @"later");
                [[NSNotificationCenter defaultCenter] removeObserver:g_filmEar];
                g_filmPlayer = nil;
                g_noted = nil;
                [g_appsWindow makeKeyAndVisible];
                then();
            });
        });
    });
}

// A game's own order: fullscreen asked for as the player is made, the film's view
// in no window; its window made once the film is loaded, the film played in it,
// the key window noted then and the film's shown; and at the film's end the noted
// one shown again and the player and the window let go of.
static void askedEarly(DPCase *c, NSString *scene, dispatch_block_t then) {
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    NSString *const path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"windows.mp4"];
    [[NSData dataWithBytes:FWSilentFilm length:sizeof FWSilentFilm] writeToFile:path atomically:YES];
    if (!g_filmEar) g_filmEar = [FWFilmWindowsEar new];
    [[NSNotificationCenter defaultCenter] removeObserver:g_filmEar];
    g_filmHeard = [NSMutableArray array];
    if (!g_appsWindow) g_appsWindow = [UIApplication sharedApplication].keyWindow;
    g_filmPlayer = [[NSClassFromString(@"MPMoviePlayerController") alloc] initWithContentURL:[NSURL fileURLWithPath:path]];
    if (!g_filmPlayer) return;
    [[NSNotificationCenter defaultCenter] addObserver:g_filmEar selector:@selector(hear:) name:nil object:g_filmPlayer];
    [g_filmPlayer setControlStyle:2];
    [g_filmPlayer setFullscreen:YES animated:NO];
    filmSays(c, scene, @"asked");
    [g_filmPlayer prepareToPlay];
    g_whenLoaded = [^{
        if (!([g_filmPlayer loadState] & 1) || g_filmsWindow) return;
        g_whenLoaded = nil;
        filmSays(c, scene, @"loaded");
        g_filmsWindow = [[UIWindow alloc] initWithFrame:g_appsWindow.frame];
        [g_filmPlayer view].frame = g_filmsWindow.bounds;
        [g_filmsWindow addSubview:[g_filmPlayer view]];
        filmSays(c, scene, @"added");
        [g_filmPlayer play];
        g_noted = [UIApplication sharedApplication].keyWindow;
        filmSays(c, scene, @"played");
        [g_filmsWindow makeKeyAndVisible];
        filmSays(c, scene, @"shown");
        DPAfter(c, 0.5, ^{ filmSays(c, scene, @"playing"); });
    } copy];
    g_whenOver = [^{
        g_whenOver = nil;
        filmSays(c, scene, @"over");
        [g_noted makeKeyAndVisible];
        filmSays(c, scene, @"back");
        sayTheNoted(c, scene, @"back");
        [[NSNotificationCenter defaultCenter] removeObserver:g_filmEar];
        g_filmPlayer = nil;
        g_filmsWindow = nil;
        DPAfter(c, 1.2, ^{
            filmSays(c, scene, @"later");
            sayTheNoted(c, scene, @"later");
        });
    } copy];
    DPAfter(c, 5, ^{
        [g_appsWindow makeKeyAndVisible];
        then();
    });
}

DP_CASE(fw_film_asked_early, behaviour) {
    askedEarly(c, @"early", ^{});
}

static void sayTheTree(DPCase *c, NSString *scene, NSString *when) {
    NSMutableArray *lines = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows)
        if (!w.hidden) paintedIn(w, 0, lines);
    DPReport(c, [NSString stringWithFormat:@"fw.film_windows.%@.%@.tree", scene, when].UTF8String, YES, nil,
             [NSString stringWithFormat:@"[%@]", [lines componentsJoinedByString:@","]]);
}

// Another game's: a film controller whose view is given the landscape screen's
// size and a quarter turn, its player asked for fullscreen, and then the player's
// own view, not the controller's, put into the app's window.
@interface NSObject (FWFilmController)
- (id)moviePlayer;
@end
static id g_filmController;

DP_CASE(fw_film_out_of_its_controller, behaviour) {
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    NSString *const path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"windows.mp4"];
    [[NSData dataWithBytes:FWSilentFilm length:sizeof FWSilentFilm] writeToFile:path atomically:YES];
    if (!g_filmEar) g_filmEar = [FWFilmWindowsEar new];
    g_filmHeard = [NSMutableArray array];
    g_appsWindow = [UIApplication sharedApplication].keyWindow;
    g_filmController = [[NSClassFromString(@"MPMoviePlayerViewController") alloc] initWithContentURL:[NSURL fileURLWithPath:path]];
    UIView *const outer = [g_filmController view];
    outer.frame = CGRectMake(0, 0, 568, 320);
    outer.transform = CGAffineTransformRotate(CGAffineTransformMakeTranslation(-124, 124), (CGFloat)M_PI_2);
    g_filmPlayer = [g_filmController moviePlayer];
    [[NSNotificationCenter defaultCenter] addObserver:g_filmEar selector:@selector(hear:) name:nil object:g_filmPlayer];
    filmSays(c, @"controllers", @"made");
    [g_filmPlayer setFullscreen:YES animated:NO];
    filmSays(c, @"controllers", @"asked");
    [g_appsWindow addSubview:[g_filmPlayer view]];
    filmSays(c, @"controllers", @"added");
    [g_filmPlayer play];
    DPAfter(c, 0.6, ^{
        filmSays(c, @"controllers", @"playing");
        sayTheTree(c, @"controllers", @"playing");
        DPAfter(c, 2, ^{
            filmSays(c, @"controllers", @"over");
            [[g_filmPlayer view] removeFromSuperview];
            [[NSNotificationCenter defaultCenter] removeObserver:g_filmEar];
            g_filmPlayer = nil;
            g_filmController = nil;
        });
    });
}

DP_CASE(fw_film_windows, behaviour) {
    filmScene(c, @"own.before", YES, YES, NO, ^{
        filmScene(c, @"own.before.animated", YES, YES, YES, ^{
            filmScene(c, @"own.after", YES, NO, NO, ^{ filmScene(c, @"app", NO, YES, NO, ^{}); });
        });
    });
}
