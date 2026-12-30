// The dispatch sources that the kernel feeds: a file's and a directory's
// changes, a process's end, a signal the app sends itself, memory pressure
// and a Mach port.
//
// What dispatch_source_create makes and what it refuses, by type, handle and
// mask. Then a source of each kind, and what is told of each thing done to
// what it watches: all of dispatch_source_get_data's answers since the last
// step, put together, and whether the handler ran at all. How often it ran is
// not said, since the kernel may put two changes into one. And beside the
// signals: what raise() and kill() of the app's own do where the signal is
// ignored, is nothing by itself, or has a handler.

#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

#import "devprobe.h"

// A source type libdispatch may lack in this release is asked for by name.
static dispatch_source_type_t typeNamed(const char *symbol) {
    return (dispatch_source_type_t)DPSym(symbol);
}

static NSString *made(const char *symbol, uintptr_t handle, unsigned long mask) {
    // Kept: one let go before it is resumed ends the process.
    static NSMutableArray *kept;
    if (!kept) kept = [NSMutableArray new];
    dispatch_source_type_t type = typeNamed(symbol);
    if (!type) return @"no such type";
    dispatch_source_t s = dispatch_source_create(type, handle, mask, dispatch_get_main_queue());
    if (!s) return @"none";
    [kept addObject:s];
    return [NSString stringWithFormat:@"made, handle %#lx mask %#lx data %#lx",
            (unsigned long)dispatch_source_get_handle(s), dispatch_source_get_mask(s),
            dispatch_source_get_data(s)];
}

DP_CASE(fw_source_made, behaviour) {
#define MADE(what, type, handle, mask) \
    DPReport(c, "fw.source.made." what, YES, nil, DPJStr(made("_dispatch_source_type_" type, handle, mask)))
    int fd = open(NSBundle.mainBundle.executablePath.fileSystemRepresentation, O_EVTONLY);
    DPReport(c, "fw.source.made.vnode", YES, nil,
             DPJBool([made("_dispatch_source_type_vnode", (uintptr_t)fd, 0x2) hasPrefix:@"made"]));
    MADE("vnode.noDescriptor", "vnode", (uintptr_t)-1, 0x2);
    MADE("vnode.closedDescriptor", "vnode", 200, 0x2);
    MADE("vnode.noMask", "vnode", 200, 0);
    MADE("vnode.everyMask", "vnode", 200, 0x7f);
    MADE("vnode.funlock", "vnode", 200, 0x100);
    MADE("vnode.unknownMask", "vnode", 200, 0x10000);
    MADE("proc.none", "proc", 0, 0x80000000ul);
    MADE("proc.every", "proc", 99999, 0xe8000000ul);
    MADE("proc.noMask", "proc", 99999, 0);
    MADE("proc.unknownMask", "proc", 99999, 0x1);
    MADE("signal.none", "signal", 0, 0);
    MADE("signal.user", "signal", SIGUSR1, 0);
    MADE("signal.kill", "signal", SIGKILL, 0);
    MADE("signal.31", "signal", 31, 0);
    MADE("signal.32", "signal", 32, 0);
    MADE("signal.mask", "signal", SIGUSR1, 1);
    MADE("memory.every", "memorypressure", 0, 0x7);
    MADE("memory.noMask", "memorypressure", 0, 0);
    MADE("memory.handle", "memorypressure", 1, 0x7);
    MADE("machSend.none", "mach_send", 0, 0x1);
    MADE("machSend.noMask", "mach_send", 0x1234, 0);
    MADE("machRecv.none", "mach_recv", 0, 0);
    MADE("machRecv.mask", "mach_recv", 0x1234, 1);
    MADE("read.noDescriptor", "read", (uintptr_t)-1, 0);
    MADE("read.mask", "read", 200, 1);
    MADE("timer.handle", "timer", 5, 0);
    MADE("timer.mask", "timer", 0, 2);
    MADE("timer.everyMask", "timer", 0, 7);
    MADE("timer.unknownMask", "timer", 0, 8);
    MADE("add.mask", "data_add", 0, 3);
    MADE("or.plain", "data_or", 0, 0);
    MADE("add.handle", "data_add", 5, 3);
#undef MADE
}

// What a source was told since it was last asked.
@interface DPSourceEar : NSObject {
@public
    dispatch_source_t source;
    dispatch_queue_t queue;
    unsigned long told;
    int runs;
    BOOL cancelled;
    BOOL elsewhere;
}
@end
@implementation DPSourceEar
@end

static char kEarsQueue;

static DPSourceEar *listen(const char *symbol, uintptr_t handle, unsigned long mask, BOOL adds) {
    DPSourceEar *e = [DPSourceEar new];
    e->queue = dispatch_queue_create("devprobe.source", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(e->queue, &kEarsQueue, &kEarsQueue, NULL);
    dispatch_source_type_t type = typeNamed(symbol);
    e->source = type ? dispatch_source_create(type, handle, mask, e->queue) : nil;
    if (!e->source) return e;
    static NSMutableArray *kept;
    if (!kept) kept = [NSMutableArray new];
    [kept addObject:e];
    __unsafe_unretained DPSourceEar *ear = e;
    dispatch_source_set_event_handler(e->source, ^{
        unsigned long data = dispatch_source_get_data(ear->source);
        if (adds) ear->told += data; else ear->told |= data;
        ear->runs++;
        if (dispatch_get_specific(&kEarsQueue) != &kEarsQueue || pthread_main_np()) ear->elsewhere = YES;
    });
    dispatch_source_set_cancel_handler(e->source, ^{ ear->cancelled = YES; });
    return e;
}

static NSString *heard(DPSourceEar *e) {
    __block NSString *said = nil;
    dispatch_sync(e->queue, ^{
        said = e->runs ? [NSString stringWithFormat:@"%#lx", e->told] : @"nothing";
        e->told = 0;
        e->runs = 0;
    });
    return said;
}

// Each step's name and what it does; its answer is read a quarter of a second
// after it was done.
static void steps(DPCase *c, NSString *prefix, DPSourceEar *e, NSArray *names, NSArray *blocks,
                  NSUInteger at, void (^then)(void)) {
    if (at == names.count) {
        then();
        return;
    }
    ((void (^)(void))blocks[at])();
    DPAfter(c, 0.25, ^{
        NSString *name = [NSString stringWithFormat:@"%@.%02d-%@", prefix, (int)at, names[at]];
        DPReport(c, name.UTF8String, YES, nil, DPJStr(heard(e)));
        steps(c, prefix, e, names, blocks, at + 1, then);
    });
}

static NSString *place(NSString *name) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-source"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:nil error:NULL];
    return name ? [dir stringByAppendingPathComponent:name] : dir;
}

static void put(NSString *path, const char *text, int flags) {
    int fd = open(path.fileSystemRepresentation, flags, 0644);
    if (fd < 0) return;
    ssize_t n = write(fd, text, strlen(text));
    if (n) close(fd);
}

DP_CASE(fw_source_file, behaviour) {
    [NSFileManager.defaultManager removeItemAtPath:place(nil) error:NULL];
    NSString *file = place(@"a"), *link_ = place(@"b"), *moved = place(@"c");
    put(file, "one", O_CREAT | O_WRONLY | O_TRUNC);
    int fd = open(file.fileSystemRepresentation, O_EVTONLY);
    DPSourceEar *e = listen("_dispatch_source_type_vnode", (uintptr_t)fd, 0x7f, NO);
    if (!e->source) {
        DPSkip(c, "fw.source.file", "no source was made");
        return;
    }
    NSArray *names = @[@"not resumed", @"resumed", @"left alone", @"more written", @"written over", @"cut short",
                       @"read", @"mode", @"linked", @"link removed", @"moved", @"suspended",
                       @"two things meanwhile, then resumed", @"written anew in its place", @"removed", @"cancelled"];
    NSArray *blocks = @[
        ^{ put(file, "two", O_WRONLY | O_APPEND); },
        ^{ dispatch_resume(e->source); },
        ^{},
        ^{ put(file, "three", O_WRONLY | O_APPEND); },
        ^{ put(file, "ONE", O_WRONLY); },
        ^{ int cut = truncate(file.fileSystemRepresentation, 2); (void)cut; },
        ^{ NSData *read = [NSData dataWithContentsOfFile:file]; if (!read) DPNote(c, @"unread"); },
        ^{ chmod(file.fileSystemRepresentation, 0600); },
        ^{ link(file.fileSystemRepresentation, link_.fileSystemRepresentation); },
        ^{ unlink(link_.fileSystemRepresentation); },
        ^{ rename(file.fileSystemRepresentation, moved.fileSystemRepresentation); },
        ^{ dispatch_suspend(e->source); put(moved, "four", O_WRONLY | O_APPEND); },
        ^{ chmod(moved.fileSystemRepresentation, 0644); dispatch_resume(e->source); },
        ^{ BOOL done = [[@"five" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:moved atomically:YES];
           if (!done) DPNote(c, @"unwritten"); },
        ^{ unlink(moved.fileSystemRepresentation); },
        ^{ dispatch_source_cancel(e->source); },
    ];
    steps(c, @"fw.source.file", e, names, blocks, 0, ^{
        DPReport(c, "fw.source.file.end", YES, nil,
                 DPJObject(@"cancel handler ran", DPJBool(e->cancelled),
                           @"says it is cancelled", DPJBool(dispatch_source_testcancel(e->source) != 0),
                           @"handler off its queue", DPJBool(e->elsewhere), nil));
        close(fd);
    });
}

// A source of one kind of change hears that kind only.
DP_CASE(fw_source_mask, behaviour) {
    NSString *file = place(@"mask");
    put(file, "one", O_CREAT | O_WRONLY | O_TRUNC);
    int fd = open(file.fileSystemRepresentation, O_EVTONLY);
    DPSourceEar *e = listen("_dispatch_source_type_vnode", (uintptr_t)fd, 0x8, NO);
    if (!e->source) {
        DPSkip(c, "fw.source.mask", "no source was made");
        return;
    }
    dispatch_resume(e->source);
    steps(c, @"fw.source.mask", e, @[@"written", @"mode", @"both"],
          @[^{ put(file, "two", O_WRONLY | O_APPEND); },
            ^{ chmod(file.fileSystemRepresentation, 0600); },
            ^{ put(file, "two", O_WRONLY | O_APPEND); chmod(file.fileSystemRepresentation, 0644); }],
          0, ^{ dispatch_source_cancel(e->source); });
}

// The Documents directory of an app that shows what is put there.
DP_CASE(fw_source_directory, behaviour) {
    NSString *dir = place(@"dir");
    [NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *(^in)(NSString *) = ^(NSString *n) { return [dir stringByAppendingPathComponent:n]; };
    int fd = open(dir.fileSystemRepresentation, O_EVTONLY);
    DPSourceEar *e = listen("_dispatch_source_type_vnode", (uintptr_t)fd, 0x7f, NO);
    if (!e->source) {
        DPSkip(c, "fw.source.directory", "no source was made");
        return;
    }
    dispatch_resume(e->source);
    NSArray *names = @[@"file made", @"file written", @"file renamed", @"directory made", @"file in that", @"directory removed",
                       @"file moved in", @"file removed", @"listed", @"itself removed"];
    NSArray *blocks = @[
        ^{ put(in(@"a"), "one", O_CREAT | O_WRONLY); },
        ^{ put(in(@"a"), "two", O_WRONLY | O_APPEND); },
        ^{ rename(in(@"a").fileSystemRepresentation, in(@"b").fileSystemRepresentation); },
        ^{ mkdir(in(@"d").fileSystemRepresentation, 0755); },
        ^{ put(in(@"d/x"), "one", O_CREAT | O_WRONLY); },
        ^{ unlink(in(@"d/x").fileSystemRepresentation); rmdir(in(@"d").fileSystemRepresentation); },
        ^{ put(place(@"outside"), "one", O_CREAT | O_WRONLY);
           rename(place(@"outside").fileSystemRepresentation, in(@"c").fileSystemRepresentation); },
        ^{ unlink(in(@"b").fileSystemRepresentation); unlink(in(@"c").fileSystemRepresentation); },
        ^{ NSArray *all = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
           if (!all) DPNote(c, @"unlisted"); },
        ^{ rmdir(dir.fileSystemRepresentation); },
    ];
    steps(c, @"fw.source.directory", e, names, blocks, 0, ^{
        dispatch_source_cancel(e->source);
        close(fd);
    });
}

// A process: the app's own, one there is not, and launchd.
DP_CASE(fw_source_process, behaviour) {
    DPSourceEar *own = listen("_dispatch_source_type_proc", (uintptr_t)getpid(), 0xe8000000ul, NO);
    DPSourceEar *none = listen("_dispatch_source_type_proc", 99999, 0x80000000ul, NO);
    DPSourceEar *first = listen("_dispatch_source_type_proc", 1, 0x80000000ul, NO);
    for (DPSourceEar *e in @[own, none, first]) if (e->source) dispatch_resume(e->source);
    DPAfter(c, 0.6, ^{
        DPReport(c, "fw.source.process.own", YES, nil, DPJStr(own->source ? heard(own) : @"none"));
        DPReport(c, "fw.source.process.notThere", YES, nil, DPJStr(none->source ? heard(none) : @"none"));
        DPReport(c, "fw.source.process.first", YES, nil, DPJStr(first->source ? heard(first) : @"none"));
        for (DPSourceEar *e in @[own, none, first]) if (e->source) dispatch_source_cancel(e->source);
    });
}

static volatile int gHandled, gHandledCode, gHandledOwn, gHandledMain;
static void handled(int number) {
    gHandled = gHandled * 100 + number;
    gHandledMain = pthread_main_np();
}
static void handledWithInfo(int number, siginfo_t *info, void *context) {
    gHandled = gHandled * 100 + number;
    gHandledCode = info ? info->si_code : -1;
    gHandledOwn = info && info->si_signo == number;
    gHandledMain = context != NULL;
}

static volatile int gInside, gDeepest, gEntered;
static void handledTwice(int number) {
    if (++gInside > gDeepest) gDeepest = gInside;
    if (++gEntered == 1) raise(number);
    --gInside;
}

// What raise() and kill() of the app's own answer, and whether what was put
// there for the signal had run by then.
DP_CASE(fw_signal_raised, behaviour) {
    signal(SIGUSR1, SIG_IGN);
    int said = raise(SIGUSR1);
    DPReport(c, "fw.signal.ignored.raise", YES, nil, DPJInt(said));
    said = kill(getpid(), SIGUSR1);
    DPReport(c, "fw.signal.ignored.kill", YES, nil, DPJInt(said));
    int nothing[] = {SIGURG, SIGCONT, SIGCHLD, SIGIO, SIGWINCH, SIGINFO};
    NSMutableArray *each = [NSMutableArray new];
    for (int i = 0; i < 6; i++) {
        signal(nothing[i], SIG_DFL);
        [each addObject:DPJInt(raise(nothing[i]))];
    }
    DPReport(c, "fw.signal.nothingByItself", YES, nil, DPJArray(each));
    gHandled = 0;
    signal(SIGUSR1, handled);
    said = raise(SIGUSR1);
    DPReport(c, "fw.signal.handler.raise", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"handled by then", DPJInt(gHandled), @"on main", DPJInt(gHandledMain), nil));
    gHandled = 0;
    said = raise(SIGUSR1);
    DPReport(c, "fw.signal.handler.again", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"handled by then", DPJInt(gHandled), nil));
    gHandled = 0;
    said = kill(getpid(), SIGUSR1);
    int then = gHandled;
    usleep(100000);
    DPReport(c, "fw.signal.handler.kill", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"handled by then", DPJInt(then), @"handled later", DPJInt(gHandled), nil));
    struct sigaction act = {0};
    act.sa_sigaction = handledWithInfo;
    act.sa_flags = SA_SIGINFO;
    sigaction(SIGUSR2, &act, NULL);
    gHandled = 0;
    said = raise(SIGUSR2);
    DPReport(c, "fw.signal.info.raise", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"handled by then", DPJInt(gHandled), @"code", DPJInt(gHandledCode),
                       @"names it", DPJInt(gHandledOwn), @"context", DPJInt(gHandledMain), nil));
    // Without SA_SIGINFO: iOS 9's kernel forgets that flag with the handler,
    // and a handler that takes the information is then given none.
    act.sa_handler = handled;
    act.sa_flags = SA_RESETHAND;
    sigaction(SIGUSR2, &act, NULL);
    gHandled = 0;
    said = raise(SIGUSR2);
    struct sigaction left = {0};
    sigaction(SIGUSR2, NULL, &left);
    DPReport(c, "fw.signal.once", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"handled by then", DPJInt(gHandled), @"back to nothing", DPJBool(left.sa_handler == SIG_DFL), nil));
    signal(SIGUSR1, handledTwice);
    said = raise(SIGUSR1);
    DPReport(c, "fw.signal.raisedInItsHandler", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"entered by then", DPJInt(gEntered), @"one inside another", DPJInt(gDeepest), nil));
    signal(SIGUSR1, handled);
    gHandled = 0;
    said = pthread_kill(pthread_self(), SIGUSR1);
    DPReport(c, "fw.signal.ownThread", YES, nil,
             DPJObject(@"answer", DPJInt(said), @"handled by then", DPJInt(gHandled), nil));
    said = raise(0);
    DPReport(c, "fw.signal.raiseZero", YES, nil, DPJInt(said));
    errno = 0;
    said = raise(40);
    DPReport(c, "fw.signal.raiseForty", YES, nil, DPJObject(@"answer", DPJInt(said), @"errno", DPJInt(errno), nil));
    signal(SIGUSR1, SIG_DFL);
    signal(SIGUSR2, SIG_DFL);
}

// A signal's source counts how often it was sent, whatever else is there.
DP_CASE(fw_source_signal, behaviour) {
    signal(SIGUSR1, SIG_IGN);
    DPSourceEar *e = listen("_dispatch_source_type_signal", SIGUSR1, 0, YES);
    if (!e->source) {
        DPSkip(c, "fw.source.signal", "no source was made");
        return;
    }
    NSArray *names = @[@"not resumed", @"resumed", @"raised", @"killed", @"another", @"suspended, raised three times", @"resumed again",
                       @"with a handler", @"cancelled, raised"];
    NSArray *blocks = @[
        ^{ raise(SIGUSR1); },
        ^{ dispatch_resume(e->source); },
        ^{ raise(SIGUSR1); },
        ^{ kill(getpid(), SIGUSR1); },
        ^{ signal(SIGUSR2, SIG_IGN); raise(SIGUSR2); },
        ^{ dispatch_suspend(e->source); raise(SIGUSR1); raise(SIGUSR1); raise(SIGUSR1); },
        ^{ dispatch_resume(e->source); },
        ^{ gHandled = 0; signal(SIGUSR1, handled); raise(SIGUSR1); },
        ^{ signal(SIGUSR1, SIG_IGN); dispatch_source_cancel(e->source); raise(SIGUSR1); },
    ];
    steps(c, @"fw.source.signal", e, names, blocks, 0, ^{
        DPReport(c, "fw.source.signal.end", YES, nil,
                 DPJObject(@"handler ran too", DPJInt(gHandled), @"cancel handler ran", DPJBool(e->cancelled), nil));
        signal(SIGUSR1, SIG_DFL);
        signal(SIGUSR2, SIG_DFL);
    });
}

// Memory pressure: nothing is told while there is none, and a send right's
// end is told where there is no such right.
DP_CASE(fw_source_quiet, behaviour) {
    DPSourceEar *memory = listen("_dispatch_source_type_memorypressure", 0, 0x6, NO);
    if (memory->source) dispatch_resume(memory->source);
    DPAfter(c, 0.6, ^{
        DPReport(c, "fw.source.quiet.memory", YES, nil, DPJStr(memory->source ? heard(memory) : @"none"));
        if (memory->source) dispatch_source_cancel(memory->source);
    });
}
