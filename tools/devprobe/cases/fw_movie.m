// MPMoviePlayerController, over a film of a second of its own: what it says of
// itself as it is made, and which notifications it posts, in what order and in
// what state, as the film is prepared, played to its end, played again, looped,
// replaced, shown over the screen and stopped; and what it says of a file that
// is not there. Lines fw.movie.<scene>.<step>, each with what the player says
// `now` and what was `heard` since the step before.
//
// MediaPlayer is loaded and not linked: it is no framework of devprobe's.

#import <UIKit/UIKit.h>
#include <dlfcn.h>

#import "fw_common.h"
#import "fw_film.h"

@protocol FWMoviePlayer
- (id)initWithContentURL:(NSURL *)url;
- (UIView *)view;
- (void)prepareToPlay;
- (void)play;
- (void)pause;
- (void)stop;
- (BOOL)isPreparedToPlay;
- (BOOL)readyForDisplay;
- (NSInteger)playbackState;
- (NSUInteger)loadState;
- (NSUInteger)movieMediaTypes;
- (NSInteger)movieSourceType;
- (NSInteger)controlStyle;
- (NSInteger)scalingMode;
- (NSInteger)repeatMode;
- (BOOL)shouldAutoplay;
- (BOOL)allowsAirPlay;
- (BOOL)isFullscreen;
- (NSTimeInterval)duration;
- (NSTimeInterval)playableDuration;
- (NSTimeInterval)initialPlaybackTime;
- (NSTimeInterval)endPlaybackTime;
- (NSTimeInterval)currentPlaybackTime;
- (void)setCurrentPlaybackTime:(NSTimeInterval)time;
- (float)currentPlaybackRate;
- (CGSize)naturalSize;
- (void)setContentURL:(NSURL *)url;
- (void)setShouldAutoplay:(BOOL)autoplay;
- (void)setRepeatMode:(NSInteger)mode;
- (void)setControlStyle:(NSInteger)style;
- (void)setInitialPlaybackTime:(NSTimeInterval)time;
- (void)setEndPlaybackTime:(NSTimeInterval)time;
- (void)setFullscreen:(BOOL)fullscreen animated:(BOOL)animated;
- (id)accessLog;
- (id)errorLog;
- (id)timedMetadata;
@end

static id<FWMoviePlayer> g_movie;
static NSMutableArray *g_heard;
static dispatch_block_t g_whenItFinishes;

// What changes as a film goes on, in a line.
static NSString *movieSays(void) {
    const CGSize size = [g_movie naturalSize];
    return [NSString stringWithFormat:@"play %ld load %lu types %lu source %ld prepared %d ready %d size %gx%g long %.1f playable %.1f",
                                      (long)[g_movie playbackState], (unsigned long)[g_movie loadState],
                                      (unsigned long)[g_movie movieMediaTypes], (long)[g_movie movieSourceType],
                                      [g_movie isPreparedToPlay], [g_movie readyForDisplay], size.width, size.height,
                                      [g_movie duration], [g_movie playableDuration]];
}

@interface FWMovieEar : NSObject
@end
@implementation FWMovieEar
- (void)hear:(NSNotification *)note {
    NSMutableString *said = [NSMutableString stringWithString:note.name];
    for (NSString *key in [note.userInfo.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id value = note.userInfo[key];
        [said appendFormat:@" %@=%@", key, [value isKindOfClass:[NSNumber class]] ? value : NSStringFromClass([value class])];
    }
    // MediaPlayer's own to itself begin with an underscore.
    if (![said hasPrefix:@"_"]) [g_heard addObject:[said stringByAppendingFormat:@": %@", movieSays()]];
    if (g_whenItFinishes && [note.name isEqualToString:@"MPMoviePlayerPlaybackDidFinishNotification"]) g_whenItFinishes();
}
@end

static FWMovieEar *g_ear;

static NSURL *filmFile(NSString *name, const void *bytes, NSUInteger length) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[name stringByAppendingString:@".mp4"]];
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    if (bytes) [[NSData dataWithBytes:bytes length:length] writeToFile:path atomically:YES];
    return [NSURL fileURLWithPath:path];
}

static NSString *g_scene;

static void step(DPCase *c, NSString *name) {
    NSMutableArray *heard = [NSMutableArray array];
    for (NSString *said in g_heard) [heard addObject:DPJStr(said)];
    [g_heard removeAllObjects];
    DPReport(c, [NSString stringWithFormat:@"fw.movie.%@.%@", g_scene, name].UTF8String, YES, nil,
             DPJObject(@"now", DPJStr(movieSays()), @"heard",
                       [NSString stringWithFormat:@"[%@]", [heard componentsJoinedByString:@","]], nil));
}

// A player for a scene, its view in the window or not. The one before is let go.
static void scene(DPCase *c, NSString *name, NSURL *film, BOOL shown) {
    dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
    if (g_ear) [[NSNotificationCenter defaultCenter] removeObserver:g_ear];
    [[g_movie view] removeFromSuperview];
    g_whenItFinishes = nil;
    g_scene = name;
    g_heard = [NSMutableArray array];
    if (!g_ear) g_ear = [FWMovieEar new];
    g_movie = [(id<FWMoviePlayer>)[NSClassFromString(@"MPMoviePlayerController") alloc] initWithContentURL:film];
    [[NSNotificationCenter defaultCenter] addObserver:g_ear selector:@selector(hear:) name:nil object:g_movie];
    if (!shown) return;
    UIView *const view = [g_movie view];
    view.frame = CGRectMake(20, 60, 192, 128);
    [[UIApplication sharedApplication].keyWindow addSubview:view];
}

// One after another, each so long after the one before.
static void inTurn(DPCase *c, NSArray *acts, NSUInteger at) {
    if (at >= acts.count) return;
    DPAfter(c, [acts[at] doubleValue], ^{
        ((dispatch_block_t)acts[at + 1])();
        inTurn(c, acts, at + 2);
    });
}

DP_CASE(fw_movie, behaviour) {
    NSURL *const silent = filmFile(@"silent", FWSilentFilm, sizeof FWSilentFilm);
    NSURL *const sounding = filmFile(@"sounding", FWSoundingFilm, sizeof FWSoundingFilm);
    inTurn(c, @[
        // As it is made, which is to play by itself, and asked to be prepared.
        @0, [^{
            scene(c, @"prepared", sounding, NO);
            if (!g_movie) return;
            DPReport(c, "fw.movie.made", YES, nil,
                     DPJStr([NSString stringWithFormat:@"%@ control %ld scaling %ld repeat %ld autoplay %d airplay %d "
                                                       @"fullscreen %d from %g to %g at %g rate %g logs %d %d metadata %d",
                                                       movieSays(), (long)[g_movie controlStyle], (long)[g_movie scalingMode],
                                                       (long)[g_movie repeatMode], [g_movie shouldAutoplay],
                                                       [g_movie allowsAirPlay], [g_movie isFullscreen],
                                                       [g_movie initialPlaybackTime], [g_movie endPlaybackTime],
                                                       [g_movie currentPlaybackTime], [g_movie currentPlaybackRate],
                                                       [g_movie accessLog] != nil, [g_movie errorLog] != nil,
                                                       [g_movie timedMetadata] != nil]));
            [g_movie view].frame = CGRectMake(20, 60, 192, 128);
            [[UIApplication sharedApplication].keyWindow addSubview:[g_movie view]];
            [g_movie prepareToPlay];
            step(c, @"asked");
        } copy],
        @3, [^{
            step(c, @"over");
            [g_movie play];
            step(c, @"again");
        } copy],
        @0.4, [^{
            [g_movie pause];
            step(c, @"paused");
            [g_movie play];
        } copy],
        @0.2, [^{
            step(c, @"on");
            [g_movie stop];
            step(c, @"stopped");
        } copy],
        @0.5, [^{
            step(c, @"later");
            [g_movie play];
            step(c, @"after a stop");
        } copy],
        @2.5, [^{
            step(c, @"over again");
            [g_movie stop];
            step(c, @"stopped once over");
        } copy],
        // Not to play by itself.
        @0.5, [^{
            step(c, @"last");
            scene(c, @"held", silent, YES);
            [g_movie setShouldAutoplay:NO];
            [g_movie prepareToPlay];
            step(c, @"asked");
        } copy],
        @1.5, [^{
            step(c, @"ready");
            [g_movie play];
            step(c, @"played");
        } copy],
        @2, [^{
            step(c, @"over");
            // Played with nothing before it.
            scene(c, @"at once", silent, YES);
            [g_movie play];
            step(c, @"played");
        } copy],
        @2.5, [^{
            step(c, @"over");
            // Never asked for anything.
            scene(c, @"untouched", silent, YES);
        } copy],
        @2.5, [^{
            step(c, @"waited");
            scene(c, @"unseen", silent, NO);
            [g_movie play];
            step(c, @"played");
        } copy],
        @2.5, [^{
            step(c, @"over");
            scene(c, @"stopped at once", silent, YES);
            [g_movie play];
            [g_movie stop];
            step(c, @"stopped");
        } copy],
        @2, [^{
            step(c, @"waited");
            // A finish handler that stops the film.
            scene(c, @"stopped as it ends", silent, YES);
            g_whenItFinishes = ^{ [g_movie stop]; };
            [g_movie play];
        } copy],
        @2.5, [^{
            g_whenItFinishes = nil;
            step(c, @"over");
            scene(c, @"missing", filmFile(@"missing", NULL, 0), YES);
            [g_movie play];
            step(c, @"played");
        } copy],
        @1.5, [^{
            step(c, @"waited");
            [g_movie play];
            step(c, @"again");
            [g_movie stop];
            step(c, @"stopped");
        } copy],
    ], 0);
}

DP_CASE(fw_movie_more, behaviour) {
    NSURL *const silent = filmFile(@"silent", FWSilentFilm, sizeof FWSilentFilm);
    NSURL *const sounding = filmFile(@"sounding", FWSoundingFilm, sizeof FWSoundingFilm);
    inTurn(c, @[
        @0, [^{
            scene(c, @"looped", silent, YES);
            if (!g_movie) return;
            [g_movie setRepeatMode:1];
            [g_movie play];
        } copy],
        @3.5, [^{
            step(c, @"on");
            [g_movie stop];
            step(c, @"stopped");
            scene(c, @"replaced", silent, YES);
            [g_movie play];
        } copy],
        @2.5, [^{
            step(c, @"over");
            [g_movie setContentURL:sounding];
            step(c, @"given another");
        } copy],
        @2, [^{
            step(c, @"waited");
            [g_movie play];
            step(c, @"played");
        } copy],
        @2.5, [^{
            step(c, @"over");
            scene(c, @"part", silent, YES);
            [g_movie setInitialPlaybackTime:0.3];
            [g_movie setEndPlaybackTime:0.6];
            [g_movie play];
        } copy],
        @2, [^{
            step(c, @"over");
            DPReport(c, "fw.movie.part.at", YES, nil, DPJDouble([g_movie currentPlaybackTime]));
            scene(c, @"over the screen", silent, YES);
            [g_movie setRepeatMode:1];
            [g_movie play];
        } copy],
        @1, [^{
            step(c, @"on");
            [g_movie setFullscreen:YES animated:NO];
            step(c, @"asked");
        } copy],
        @1.5, [^{
            step(c, @"full");
            DPReport(c, "fw.movie.over the screen.is", YES, nil, DPJInt([g_movie isFullscreen]));
            [g_movie setFullscreen:NO animated:NO];
            step(c, @"asked back");
        } copy],
        @1.5, [^{
            step(c, @"back");
            [g_movie setFullscreen:YES animated:YES];
            step(c, @"asked slowly");
        } copy],
        @1.5, [^{
            step(c, @"full slowly");
            [g_movie setRepeatMode:0];
        } copy],
        @2, [^{
            step(c, @"over");
            DPReport(c, "fw.movie.over the screen.is once over", YES, nil, DPJInt([g_movie isFullscreen]));
            [g_movie setFullscreen:NO animated:NO];
        } copy],
        @1, [^{
            step(c, @"last");
            [[g_movie view] removeFromSuperview];
        } copy],
    ], 0);
}
