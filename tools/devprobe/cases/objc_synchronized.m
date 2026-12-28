// @synchronized between threads: who is kept out, by what the object is, and
// that the way out is taken whichever way the section is left; and an atomic
// property read by one thread while another sets it.
//
// A line objc.sync.kept-out:<object> says whether a second thread that asked
// for the section while the main thread was in it was still outside 200 ms
// later, and whether it was let in once the main thread had left.

#import <Foundation/Foundation.h>
#include <objc/objc-sync.h>
#include <unistd.h>

#import "devprobe.h"

@interface OBSyncWalk : NSObject
@property(strong) NSString *name;  // atomic
@property(strong) void (^block)(void);
+ (id)own;
@end

@implementation OBSyncWalk
+ (id)own {
    return self;
}
@end

static dispatch_queue_t others(void) {
    return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
}

// Whether another thread can be in a section on `object` now, asked for
// `seconds` at most.
static BOOL letIn(id object, double seconds) {
    dispatch_semaphore_t in = dispatch_semaphore_create(0);
    dispatch_async(others(), ^{
        @synchronized(object) {
            dispatch_semaphore_signal(in);
        }
    });
    return dispatch_semaphore_wait(in, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0;
}

static void keptOut(DPCase *c, const char *what, id mine, id theirs) {
    __block BOOL in = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    BOOL while_in;
    @synchronized(mine) {
        dispatch_async(others(), ^{
            @synchronized(theirs) {
                in = YES;
            }
            dispatch_semaphore_signal(done);
        });
        usleep(200000);
        while_in = in;
    }
    const BOOL after = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5ll * NSEC_PER_SEC)) == 0;
    char name[96];
    snprintf(name, sizeof name, "objc.sync.kept-out:%s", what);
    DPReport(c, name, YES, nil, DPJStr([NSString stringWithFormat:@"%s, then %s", while_in ? "went in" : "waited",
                                                                  after ? "in" : "still out"]));
}

static int leftByReturn(id object) {
    @synchronized(object) {
        return 1;
    }
}

DP_CASE(objc_synchronized, behaviour) {
    NSObject *one = [[NSObject alloc] init], *two = [[NSObject alloc] init];
    id nothing = c ? nil : one;
    DPReport(c, "objc.sync.nil", YES, nil,
             DPJStr([NSString stringWithFormat:@"%d %d", objc_sync_enter(nothing), objc_sync_exit(nothing)]));
    DPReport(c, "objc.sync.exit:never-entered", YES, nil,
             DPJStr([NSString stringWithFormat:@"%d", objc_sync_exit(one)]));
    objc_sync_enter(one);
    objc_sync_enter(one);
    __block int stranger = 1;
    dispatch_semaphore_t asked = dispatch_semaphore_create(0);
    dispatch_async(others(), ^{
        stranger = objc_sync_exit(one);
        dispatch_semaphore_signal(asked);
    });
    dispatch_semaphore_wait(asked, DISPATCH_TIME_FOREVER);
    const int first = objc_sync_exit(one);
    const BOOL between = letIn(one, 0.2);
    const int second = objc_sync_exit(one);
    DPReport(c, "objc.sync.exit:another-thread's", YES, nil, DPJStr([NSString stringWithFormat:@"%d", stranger]));
    DPReport(c, "objc.sync.exit:twice-entered", YES, nil,
             DPJStr([NSString stringWithFormat:@"%d, another %s, %d, another %s", first, between ? "in" : "kept out",
                                               second, letIn(one, 5) ? "in" : "kept out"]));
    objc_sync_enter(one);
    DPReport(c, "objc.sync.other-object", YES, nil, DPJStr(letIn(two, 5) ? @"in" : @"kept out"));
    objc_sync_exit(one);

    keptOut(c, "instance", one, one);
    keptOut(c, "class-and-self", [OBSyncWalk class], [OBSyncWalk own]);
    keptOut(c, "class-by-name", [OBSyncWalk class], NSClassFromString(@"OBSyncWalk"));
    keptOut(c, "class-of-instance", [OBSyncWalk class], [[[OBSyncWalk alloc] init] class]);
    keptOut(c, "framework-class", [NSString class], NSClassFromString(@"NSString"));
    keptOut(c, "literal", @"objc.sync.literal", @"objc.sync.literal");
    keptOut(c, "framework-singleton", [NSFileManager defaultManager], [NSFileManager defaultManager]);
    NSArray *holder = @[ two ];
    keptOut(c, "out-of-a-container", two, holder[0]);

    // Left by a return, by a throw, by a framework's raise, by a break.
    leftByReturn(one);
    DPReport(c, "objc.sync.left-by:return", YES, nil, DPJStr(letIn(one, 5) ? @"free" : @"held"));
    @try {
        @synchronized(one) {
            @throw [NSException exceptionWithName:@"OBSync" reason:@"" userInfo:nil];
        }
    } @catch (NSException *e) {
    }
    DPReport(c, "objc.sync.left-by:throw", YES, nil, DPJStr(letIn(one, 5) ? @"free" : @"held"));
    @try {
        @synchronized(one) {
            [[holder mutableCopy] removeObjectAtIndex:5];
        }
    } @catch (NSException *e) {
    }
    DPReport(c, "objc.sync.left-by:framework-raise", YES, nil, DPJStr(letIn(one, 5) ? @"free" : @"held"));

    // Four threads on one array, each round a search, an add and a removal.
    NSMutableArray *shared = [NSMutableArray array];
    __block int raised = 0, overlapped = 0;
    __block volatile int inside = 0;
    dispatch_group_t group = dispatch_group_create();
    for (int t = 0; t < 4; t++) {
        dispatch_group_async(group, others(), ^{
            for (int i = 0; i < 2000; i++) {
                @autoreleasepool {
                    NSNumber *mine = @(t * 10000 + i);
                    @try {
                        @synchronized(shared) {
                            if (inside++) overlapped++;
                            [shared indexOfObject:mine];
                            [shared addObject:mine];
                            if (shared.count > 20) [shared removeObjectAtIndex:0];
                            inside--;
                        }
                    } @catch (NSException *e) {
                        raised++;
                    }
                }
            }
        });
    }
    const BOOL ended = dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 60ll * NSEC_PER_SEC)) == 0;
    DPReport(c, "objc.sync.four-threads", YES, nil,
             DPJStr([NSString stringWithFormat:@"%s, %d raised, %d overlapped, %lu left", ended ? "ended" : "stuck",
                                               raised, overlapped, (unsigned long)shared.count]));
}

DP_CASE(objc_atomic_property, behaviour) {
    // One thread sets, two read and use what they read.
    OBSyncWalk *walk = [[OBSyncWalk alloc] init];
    walk.name = [NSString stringWithFormat:@"name %d", 0];
    __block int right = 0;
    __block volatile BOOL over = NO;
    dispatch_group_t readers = dispatch_group_create(), writer = dispatch_group_create();
    dispatch_group_async(writer, others(), ^{
        for (int i = 1; !over; i++) {
            @autoreleasepool {
                walk.name = [NSString stringWithFormat:@"name %d", i];
            }
        }
    });
    for (int t = 0; t < 2; t++) {
        dispatch_group_async(readers, others(), ^{
            int mine = 0;
            for (int i = 0; i < 20000; i++) {
                @autoreleasepool {
                    NSString *name = walk.name;
                    if ([name hasPrefix:@"name "]) mine++;
                }
            }
            @synchronized(walk) {
                right += mine;
            }
        });
    }
    const BOOL ended = dispatch_group_wait(readers, dispatch_time(DISPATCH_TIME_NOW, 60ll * NSEC_PER_SEC)) == 0;
    over = YES;
    dispatch_group_wait(writer, dispatch_time(DISPATCH_TIME_NOW, 5ll * NSEC_PER_SEC));
    DPReport(c, "objc.atomic.read-while-set", YES, nil,
             DPJStr([NSString stringWithFormat:@"%s, %d of 40000 right", ended ? "ended" : "stuck", right]));
}
