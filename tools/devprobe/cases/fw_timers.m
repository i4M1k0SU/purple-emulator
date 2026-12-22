// Timers (device, and one behaviour case): how a CADisplayLink ticks at a
// frame interval of 1 and of 2 -- its duration, the spacing of its
// timestamps and how far behind the clock its timestamp is when its target
// is told -- and how often a repeating NSTimer of a millisecond and of no
// interval fires. Games of the era kept time by these. Spacings are
// said by their median and extremes, to a tenth of a millisecond; a run is
// not the same twice, so these lines are measured, not compared bit for bit.
//
// And (behaviour) the order the main run loop runs what is put on it from
// one turn: a block given to the main queue, a perform after no delay, a
// timer of no interval, a perform on the main thread, a run-loop block.
// Lines fw.timers.<what>.

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPTicker : NSObject {
  @public
    NSMutableArray *stamps;   // the link's timestamp at each tick
    NSMutableArray *behind;   // CACurrentMediaTime() minus that timestamp
    NSMutableArray *fired;    // CACurrentMediaTime() at each timer's fire
    double duration;
}
@end

@implementation DPTicker
- (instancetype)init {
    if ((self = [super init])) {
        stamps = [NSMutableArray array];
        behind = [NSMutableArray array];
        fired = [NSMutableArray array];
    }
    return self;
}
- (void)tick:(CADisplayLink *)link {
    [stamps addObject:@(link.timestamp)];
    [behind addObject:@(CACurrentMediaTime() - link.timestamp)];
    duration = link.duration;
}
- (void)fire:(NSTimer *)t {
    [fired addObject:@(CACurrentMediaTime())];
}
@end

static double tenth(double seconds) { return round(seconds * 10000) / 10; }

// The median and extremes of the spacing of a list of times, in ms.
static NSString *spacing(NSArray *times) {
    if (times.count < 2) return DPJObject(@"count", DPJUInt(times.count), nil);
    NSMutableArray *gaps = [NSMutableArray array];
    for (NSUInteger i = 1; i < times.count; i++) [gaps addObject:@([times[i] doubleValue] - [times[i - 1] doubleValue])];
    [gaps sortUsingSelector:@selector(compare:)];
    return DPJObject(@"count", DPJUInt(times.count), @"medianMs", DPJDouble(tenth([gaps[gaps.count / 2] doubleValue])),
                     @"minMs", DPJDouble(tenth([gaps.firstObject doubleValue])),
                     @"maxMs", DPJDouble(tenth([gaps.lastObject doubleValue])), nil);
}

static NSString *median(NSArray *values) {
    if (!values.count) return @"null";
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    return DPJDouble(tenth([sorted[sorted.count / 2] doubleValue]));
}

DP_CASE(fw_display_link, device) {
    DPTicker *one = [DPTicker new], *two = [DPTicker new];
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:one selector:@selector(tick:)];
    const NSInteger initialInterval = link.frameInterval;
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:(__bridge NSString *)kCFRunLoopCommonModes];
    DPAfter(c, 0.5, ^{
        [link invalidate];
        CADisplayLink *slow = [CADisplayLink displayLinkWithTarget:two selector:@selector(tick:)];
        slow.frameInterval = 2;
        const NSInteger set = slow.frameInterval;
        [slow addToRunLoop:[NSRunLoop mainRunLoop] forMode:(__bridge NSString *)kCFRunLoopCommonModes];
        DPAfter(c, 0.5, ^{
            [slow invalidate];
            DPReport(c, "fw.timers.CADisplayLink", one->stamps.count > 0, nil,
                     DPJObject(@"initialFrameInterval", DPJInt(initialInterval), @"setFrameInterval2", DPJInt(set),
                               @"interval1.durationMs", DPJDouble(tenth(one->duration)), @"interval1.timestamps", spacing(one->stamps),
                               @"interval1.behindMs", median(one->behind),
                               @"interval2.durationMs", DPJDouble(tenth(two->duration)), @"interval2.timestamps", spacing(two->stamps),
                               @"interval2.behindMs", median(two->behind), nil));
        });
    });
}

DP_CASE(fw_timer_fires, device) {
    DPTicker *ms = [DPTicker new], *none = [DPTicker new];
    NSTimer *t1 = [NSTimer scheduledTimerWithTimeInterval:0.001 target:ms selector:@selector(fire:) userInfo:nil repeats:YES];
    DPAfter(c, 0.3, ^{
        [t1 invalidate];
        NSTimer *t0 = [NSTimer scheduledTimerWithTimeInterval:0 target:none selector:@selector(fire:) userInfo:nil repeats:YES];
        const NSTimeInterval said = t0.timeInterval;
        DPAfter(c, 0.1, ^{
            [t0 invalidate];
            DPReport(c, "fw.timers.NSTimer", YES, nil,
                     DPJObject(@"interval0.001.in0.3s", spacing(ms->fired), @"interval0.timeInterval", DPJDouble(said),
                               @"interval0.in0.1s", spacing(none->fired), nil));
        });
    });
}

@interface DPOrderNoter : NSObject
@property (nonatomic) DPCase *probe;
- (void)note:(NSString *)what;
- (void)fire:(NSTimer *)t;
@end

@implementation DPOrderNoter
- (void)note:(NSString *)what {
    DPNote(self.probe, what);
}
- (void)fire:(NSTimer *)t {
    DPNote(self.probe, t.userInfo);
}
@end

DP_CASE(fw_run_loop_order, behaviour) {
    DPOrderNoter *n = [DPOrderNoter new];
    n.probe = c;
    dispatch_async(dispatch_get_main_queue(), ^{ DPNote(c, @"dispatch_async"); });
    [n performSelector:@selector(note:) withObject:@"performSelector:afterDelay:0" afterDelay:0];
    // Kept in a variable: a result let go of unused is
    // objc_unsafeClaimAutoreleasedReturnValue, which is iOS 10's.
    NSTimer *once = [NSTimer scheduledTimerWithTimeInterval:0 target:n selector:@selector(fire:) userInfo:@"NSTimer:0"
                                                    repeats:NO];
    [n performSelectorOnMainThread:@selector(note:) withObject:@"performSelectorOnMainThread" waitUntilDone:NO];
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ DPNote(c, @"CFRunLoopPerformBlock"); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0), dispatch_get_main_queue(), ^{ DPNote(c, @"dispatch_after:0"); });
    [n performSelector:@selector(note:) withObject:@"performSelector:afterDelay:0.second" afterDelay:0];
    dispatch_async(dispatch_get_main_queue(), ^{ DPNote(c, @"dispatch_async.second"); });
    DPNote(c, @"returned");
    DPAfter(c, 0.3, ^{
        DPReport(c, "fw.timers.runLoopOrder", YES, nil, DPJEvents(c));
        (void)n;
        (void)once;
    });
}
