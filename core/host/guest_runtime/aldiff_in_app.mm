// Part of core/host/guest_runtime.mm: m32run's --aldiff, run inside the app
// when it is launched with IOS32_ALDIFF.
//
// m32run asks one script of OpenAL calls of Apple's OpenAL and of the
// AVAudioEngine backend (core/src/al_engine.mm) and prints both answers to
// every step, with DIFF where they differ -- on a Mac, so the framework it
// reads is macOS's. The engine is to become the default on iOS, and is held to
// iOS's framework there; this runs the same script, compiled here by being
// included whole, in the app on a simulator or a phone, and writes the same
// lines to Documents/aldiff.txt in the app's data container. docs/audio.md
// ("The same script in the app") says how to start it and fetch the file.
//
// What m32run sets up for --aldiff, and this does the same: a guest window
// (GuestMemory), an image loaded into it (Loader), and an Interpreter over them
// whose registers carry each call's arguments to an AlBridge of each backend's;
// none of the image's code runs. m32run is handed an image. The app's bundle
// carries none -- the one piece of guest code in it is a library, gzipped,
// that has to be converted before anything can load it -- so this makes one
// with no code in it, as m32run's --interpreter-diff does (alDiffEmptyImage),
// written to the app's temporary directory, mapped, and the file taken away
// again at once.
//
// It makes no sound, here least of all: a simulator's sound is the Mac's, and
// a phone is in someone's hand. Every buffer the script hands either backend
// is read on its way (aldiff::Run::mustBeSilence) and the process ends at one
// that is not silence, before the backend has it; the listener's gain is as
// on the Mac, zero in the contexts that play but once (docs/audio.md, "The
// differential harness"); and the session's category is Ambient, which the
// ring/silent switch mutes and which leaves another app's audio playing
// rather than stopping it.
//
// The launcher is never made while this runs (Ios32App shows one line in its
// place), so no catalog is read, nothing in the container is moved or swept
// and no guest can be started. The phone is kept awake for the run -- a
// locked phone sends the app to the background, where the engine stops by
// design and the framework's output with it, and every timed answer after it
// would be wrong -- and the times the app went to the background anyway are
// said at the end. It holds a background task, so that a run sent there
// goes on rather than freezing; if the system takes the time back first, the
// file says so at once, and its last line too should the run ever finish.
//
// The app ends itself when the script is done, the file synced: a process that
// has gone is what can be waited for on a phone without reading a file that is
// still being written. With _exit, once the file is synced, rather than exit:
// the two backends' audio threads may still be winding down, and the static
// destructors exit would run are the ones they use.

#include <atomic>
#include <chrono>
#include <cmath>
#include <initializer_list>
#include <map>
#include <set>
#include <string>
#include <tuple>
#include <vector>

#include <fcntl.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "../m32run/probe_aldiff.cpp"

namespace {

// What the run is told before it starts, read on the main thread.
struct AlDiffSetup {
    std::string said;
    int cycles = 8;
};

// How many times the app went to the background while the script ran, and
// whether the system took back the background time the run holds.
std::atomic<int> g_aldiff_backgrounded{0};
std::atomic<bool> g_aldiff_cut_short{false};

// IOS32_ALDIFF_CYCLES, the memory cycles after the steps: m32run's CYCLES,
// 8 when it is not given, as there. Fewer than two runs none.
int alDiffCycles() {
    const char* v = getenv("IOS32_ALDIFF_CYCLES");
    if (!v || !*v) return 8;
    const int n = atoi(v);
    return n < 0 ? 0 : n > 64 ? 64 : n;
}

// Which device and system the answers are from, and which build asked.
std::string alDiffSaid(int cycles) {
    char machine[64] = "?";
#if TARGET_OS_SIMULATOR
    const char* model = getenv("SIMULATOR_MODEL_IDENTIFIER");
    snprintf(machine, sizeof machine, "%s", model && *model ? model : "?");
    const char* where = "simulator";
#else
    size_t n = sizeof machine;
    if (sysctlbyname("hw.machine", machine, &n, nullptr, 0) != 0) snprintf(machine, sizeof machine, "?");
    const char* where = "device";
#endif
    NSString* stamp = nil;
    if (NSString* p = [NSBundle.mainBundle pathForResource:@"ios32-commit" ofType:@"txt"])
        stamp = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    UIDevice* d = UIDevice.currentDevice;
    char b[256];
    snprintf(b, sizeof b, "%s %s, %s %s, build %s, %d memory cycles", where, machine, d.systemName.UTF8String,
             d.systemVersion.UTF8String, stamp.length ? stamp.UTF8String : "?", cycles);
    return b;
}

// An image with no code: a header, one empty string, and one segment of a
// host page, read-only. The page is the script's: one step hands a backend
// memory the guest may not write, and looks below its own range for it, which
// a converted app's __TEXT gives m32run; with no page there the step says so
// instead, and its line would not be the Mac's.
bool alDiffEmptyImage(Image* img, std::string* err) {
    ImageHeader h{};
    memcpy(h.magic, "IOS32IMG", 8);
    h.version = kImageVersion;
    h.lowering = kLoweringRevision;
    h.vm_base = 0x00F00000u;
    h.vm_size = 0x4000;
    h.pcmap_base = h.vm_base;
    h.n_seg = 1;
    h.off_seg = sizeof h;
    const uint32_t end = sizeof h + sizeof(ImageSegment);
    h.off_sect = h.off_bind = h.off_func = h.off_init = h.off_code = h.off_pcmap = end;
    h.off_export = h.off_rebase = end;
    h.off_str = end;
    h.sz_str = 1;
    const ImageSegment seg{h.vm_base, h.vm_size, end, 0, kProtRead, 0};
    const char nul = 0;
    NSString* path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"ios32-aldiff-%d.i32", getpid()]];
    const int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        *err = std::string("cannot write ") + path.UTF8String + ": " + strerror(errno);
        return false;
    }
    const bool written = write(fd, &h, sizeof h) == static_cast<ssize_t>(sizeof h) &&
                         write(fd, &seg, sizeof seg) == static_cast<ssize_t>(sizeof seg) && write(fd, &nul, 1) == 1;
    close(fd);
    const bool ok = written && img->open(path.fileSystemRepresentation, err);
    if (!written) *err = std::string("cannot write ") + path.UTF8String;
    unlink(path.fileSystemRepresentation);
    return ok;
}

// A crash during the run, said at the end of the file before the process goes
// as it would have: which signal, where, and the frames of the thread it was
// on. On a phone the file is the account of the run there is to fetch, and the
// steps are printed only once both backends have answered them all. Not
// async-signal-safe -- snprintf, and backtrace_symbols_fd's first use -- which
// a tool whose process is ending anyway can afford: at worst the line is lost.
void alDiffCrashed(int sig, siginfo_t* info, void*) {
    char b[160];
    const int n = snprintf(b, sizeof b, "\n== aldiff in the app: signal %d at %p; the run ends here\n", sig,
                           info ? info->si_addr : nullptr);
    if (n > 0) write(STDOUT_FILENO, b, static_cast<size_t>(n) < sizeof b ? n : sizeof b - 1);
    void* frames[64];
    backtrace_symbols_fd(frames, backtrace(frames, 64), STDOUT_FILENO);
    fsync(STDOUT_FILENO);
    signal(sig, SIG_DFL);
    raise(sig);
}

void alDiffCatchCrashes() {
    // A stack of its own for this thread, the run's, so that the run can say
    // its stack ran out. sigaltstack is a thread's: a crash on another thread
    // whose stack ran out is not said.
    stack_t alt{};
    alt.ss_size = 64 * 1024;
    alt.ss_sp = malloc(alt.ss_size);
    if (alt.ss_sp) sigaltstack(&alt, nullptr);
    struct sigaction sa {};
    sa.sa_sigaction = alDiffCrashed;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    for (int sig : {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP}) sigaction(sig, &sa, nullptr);
}

// The run, on a thread of its own: every line the script prints goes to
// Documents/aldiff.txt, unbuffered, as m32run's stdout is.
void alDiffRun(const AlDiffSetup& s) {
    int status = 1;
    @autoreleasepool {
        NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString* path = [docs stringByAppendingPathComponent:@"aldiff.txt"];
        const int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) {
            NSLog(@"ios32: aldiff: cannot write %@: %s", path, strerror(errno));
            _exit(1);
        }
        NSLog(@"ios32: aldiff: the answers go to %@", path);
        fflush(stdout);
        if (fd != STDOUT_FILENO) {
            dup2(fd, STDOUT_FILENO);
            close(fd);
        }
        setvbuf(stdout, nullptr, _IONBF, 0);
        alDiffCatchCrashes();
        printf("== aldiff in the app: %s\n", s.said.c_str());

        AVAudioSession* ses = AVAudioSession.sharedInstance;
        NSError* refused = nil;
        const BOOL set = [ses setCategory:AVAudioSessionCategoryAmbient error:&refused];
        AVAudioSessionPortDescription* out = ses.currentRoute.outputs.firstObject;
        printf("  session: %s%s, %g Hz, IO buffer %.1f ms, output %s, other audio %s\n", ses.category.UTF8String,
               set ? "" : " (Ambient refused)", ses.sampleRate, ses.IOBufferDuration * 1000.0,
               out ? out.portType.UTF8String : "none", ses.otherAudioPlaying ? "playing" : "none");

        Image img;
        GuestMemory memory;
        Loader loader;
        std::string err;
        if (!alDiffEmptyImage(&img, &err) || !memory.reserve(&err) || !loader.load(img, memory, &err))
            printf("  error: %s\n", err.c_str());
        else  // run() says its own early failures here too
            status = aldiff::run(img, memory, loader, s.cycles);
        // run() leaves the counts at 0 where it returned before comparing.
        char counts[64] = "no steps compared";
        if (aldiff::g_steps)
            snprintf(counts, sizeof counts, "%zu steps, %zu DIFF", aldiff::g_steps, aldiff::g_diffs);
        printf("\n== aldiff in the app: %s, status %d, in the background %d times, cut short: %s\n", counts,
               status, g_aldiff_backgrounded.load(), g_aldiff_cut_short.load() ? "yes" : "no");
        printf("== aldiff done\n");
        fflush(stdout);
        fsync(STDOUT_FILENO);
        NSLog(@"ios32: aldiff: done, %s, status %d", counts, status);
        // Here, before anything made above is destroyed: the file is complete.
        _exit(status == 0 ? 0 : 1);
    }
}

void alDiffStartThread(AlDiffSetup* s) {
    NSThread* t = [[NSThread alloc] initWithBlock:^{
      alDiffRun(*s);
    }];
    t.name = @"ios32.aldiff";
    // m32run runs the script on its main thread, 8 MB of stack on a Mac.
    t.stackSize = 8u << 20;
    t.qualityOfService = NSQualityOfServiceUserInitiated;
    [t start];
    [t release];
}

}  // namespace

@implementation Ios32Runtime (AlDiff)

+ (BOOL)alDiffRequested {
    const char* v = getenv("IOS32_ALDIFF");
    return v && *v && strcmp(v, "0") != 0;
}

+ (void)startAlDiff {
    static BOOL started = NO;
    if (started || ![self alDiffRequested]) return;
    started = YES;
    UIApplication* app = UIApplication.sharedApplication;
    app.idleTimerDisabled = YES;
    // Held for the run, which ends the process: a run sent to the background
    // goes on, its answers there no longer comparable but its file finished.
    static UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [app beginBackgroundTaskWithName:@"ios32.aldiff"
                          expirationHandler:^{
                            g_aldiff_cut_short.store(true);
                            static const char said[] =
                                "\n== aldiff in the app: the system took the background time back; the run is "
                                "cut short here\n";
                            write(STDOUT_FILENO, said, sizeof said - 1);
                            fsync(STDOUT_FILENO);
                            [UIApplication.sharedApplication endBackgroundTask:task];
                            task = UIBackgroundTaskInvalid;
                          }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification*) {
                                                  g_aldiff_backgrounded.fetch_add(1);
                                                }];
    const int cycles = alDiffCycles();
    AlDiffSetup* s = new AlDiffSetup{alDiffSaid(cycles), cycles};
    // Once the app is active: the engine reads the app's state when its first
    // engine is made, and the step from inactive to active at a launch is not
    // to fall inside the script's first steps.
    if (app.applicationState == UIApplicationStateActive) {
        alDiffStartThread(s);
        return;
    }
    static id waiting = nil;
    waiting = [[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                               object:nil
                                                                queue:NSOperationQueue.mainQueue
                                                           usingBlock:^(NSNotification*) {
                                                             if (!waiting) return;
                                                             [NSNotificationCenter.defaultCenter removeObserver:waiting];
                                                             [waiting release];
                                                             waiting = nil;
                                                             alDiffStartThread(s);
                                                           }] retain];
}

@end
