// When an audio queue that renders offline gives its buffers back (behaviour).
// A game that decodes through AudioQueueOfflineRender refills a buffer in the
// queue's callback, reads the stream's last samples and closes the file the
// callback reads from; so whether a callback can come after the render that
// used the buffer up, and on which thread, decides whether that game lives.
//
// Three buffers of silence are fed from the callback until twelve have gone in,
// as such a decoder does, and the queue is then rendered until it is empty. Each
// line is the order of what happened: "render", "gave N" (its end, with the
// frames it gave), "buffer N" for a callback inside a render and "late N" for one
// outside, with "elsewhere" where the thread was not the one that renders.
// Lines fw.audioqueue.offline.<how it was made>.
//
// And two threads that decode so at once, each a sound after another on a queue
// of its own, as a game's sounds and its music are: how many each got through in
// ten seconds, of forty. Line fw.audioqueue.offline.two-threads.

#import <pthread.h>

#import "fw_audio.h"

typedef struct {
    __unsafe_unretained NSMutableArray *events;
    pthread_t thread;
    volatile bool rendering;
    int fed, left;
    AudioQueueBufferRef buffers[3];
} DPOffline;

static void offlineSay(DPOffline *o, NSString *what) {
    @synchronized(o->events) {
        if (o->events.count < 90) [o->events addObject:DPJStr(what)];
    }
}

static void offlineFeed(DPOffline *o, AudioQueueRef q, AudioQueueBufferRef b) {
    if (o->left <= 0) return;
    o->left--;
    o->fed++;
    b->mAudioDataByteSize = 1024;
    memset(b->mAudioData, 0, 1024);
    const OSStatus st = AudioQueueEnqueueBuffer(q, b, 0, NULL);
    if (st != noErr) offlineSay(o, [NSString stringWithFormat:@"enqueue %d", (int)st]);
}

static void offlineOutput(void *user, AudioQueueRef q, AudioQueueBufferRef b) {
    DPOffline *o = user;
    int which = -1;
    for (int i = 0; i < 3; i++)
        if (o->buffers[i] == b) which = i;
    offlineSay(o, [NSString stringWithFormat:@"%s %d%s", o->rendering ? "buffer" : "late", which,
                                             pthread_equal(pthread_self(), o->thread) ? "" : " elsewhere"]);
    offlineFeed(o, q, b);
}

static void offlineRun(DPCase *c, const char *name, CFRunLoopRef loop, bool stop) {
    if (!DPStep(c, name)) return;
    FWTry(c, name, ^{
        AudioStreamBasicDescription pcm = {22050, kAudioFormatLinearPCM,
                                           kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
        NSMutableArray *events = [NSMutableArray array];
        DPOffline *o = calloc(1, sizeof *o);
        o->events = events;
        o->thread = pthread_self();
        o->left = 12;
        AudioQueueRef q = NULL;
        const OSStatus made = AudioQueueNewOutput(&pcm, offlineOutput, o, loop, loop ? kCFRunLoopCommonModes : NULL, 0, &q);
        if (made != noErr) {
            DPReport(c, name, false, nil, DPJObject(@"made", FWJStatus(made), nil));
            free(o);
            return;
        }
        AudioChannelLayout layout;
        memset(&layout, 0, sizeof layout);
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
        const OSStatus format = AudioQueueSetOfflineRenderFormat(q, &pcm, &layout);
        AudioQueueBufferRef capture = NULL;
        AudioQueueAllocateBuffer(q, 4096, &capture);
        for (int i = 0; i < 3; i++) AudioQueueAllocateBuffer(q, 1024, &o->buffers[i]);
        for (int i = 0; i < 3; i++) offlineFeed(o, q, o->buffers[i]);
        const OSStatus started = AudioQueueStart(q, NULL);
        AudioTimeStamp at;
        memset(&at, 0, sizeof at);
        at.mFlags = kAudioTimeStampSampleTimeValid;
        int empty = 0;
        for (int i = 0; i < 16 && empty < 3; i++) {
            offlineSay(o, @"render");
            o->rendering = true;
            const OSStatus st = AudioQueueOfflineRender(q, &at, capture, i ? 400 : 0);
            o->rendering = false;
            const UInt32 frames = capture->mAudioDataByteSize / 4;
            offlineSay(o, st == noErr ? [NSString stringWithFormat:@"gave %u", (unsigned)frames]
                                      : [NSString stringWithFormat:@"status %d", (int)st]);
            at.mSampleTime += frames;
            if (i && !frames) empty++;
            // Half way, a rest: a callback that waits for nothing but time comes here.
            if (i == 4) {
                [NSThread sleepForTimeInterval:0.1];
                offlineSay(o, @"slept");
            }
        }
        [NSThread sleepForTimeInterval:0.1];
        offlineSay(o, @"slept");
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
        offlineSay(o, @"run loop turned");
        if (stop) {
            // Two buffers given and never rendered: what a stop makes of them.
            o->left = 2;
            offlineFeed(o, q, o->buffers[0]);
            offlineFeed(o, q, o->buffers[1]);
            o->left = 0;
            offlineSay(o, @"stop");
            AudioQueueStop(q, true);
            offlineSay(o, @"stopped");
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
        }
        offlineSay(o, @"dispose");
        AudioQueueDispose(q, true);
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
        offlineSay(o, @"disposed");
        // o is kept: a late callback would read it.
        @synchronized(events) {
            DPReport(c, name, format == noErr && started == noErr, nil,
                     DPJObject(@"format", FWJStatus(format), @"start", FWJStatus(started), @"fed", DPJInt(o->fed),
                               @"events", DPJArray(events), nil));
        }
        CFBridgingRetain(events);
    });
}

typedef struct {
    int left;
    volatile int sounds;
} DPDecoder;

static void decoderFeed(DPDecoder *d, AudioQueueRef q, AudioQueueBufferRef b) {
    if (d->left-- <= 0) return;
    b->mAudioDataByteSize = 1024;
    memset(b->mAudioData, 0, 1024);
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void decoderOutput(void *user, AudioQueueRef q, AudioQueueBufferRef b) {
    // The file the next samples come from is slower than the queue.
    usleep(500);
    decoderFeed(user, q, b);
}

static void *decoderBody(void *user) {
    DPDecoder *d = user;
    AudioStreamBasicDescription pcm = {22050, kAudioFormatLinearPCM,
                                       kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    AudioChannelLayout layout;
    memset(&layout, 0, sizeof layout);
    layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
    for (int i = 0; i < 40; i++) {
        AudioQueueRef q = NULL;
        if (AudioQueueNewOutput(&pcm, decoderOutput, d, NULL, NULL, 0, &q) != noErr) break;
        AudioQueueSetOfflineRenderFormat(q, &pcm, &layout);
        AudioQueueBufferRef capture = NULL, buffers[3];
        AudioQueueAllocateBuffer(q, 4096, &capture);
        d->left = 12;
        for (int j = 0; j < 3; j++) AudioQueueAllocateBuffer(q, 1024, &buffers[j]);
        for (int j = 0; j < 3; j++) decoderFeed(d, q, buffers[j]);
        AudioQueueStart(q, NULL);
        AudioTimeStamp at;
        memset(&at, 0, sizeof at);
        at.mFlags = kAudioTimeStampSampleTimeValid;
        for (int j = 0; j < 16; j++) {
            if (AudioQueueOfflineRender(q, &at, capture, j ? 400 : 0) != noErr) break;
            at.mSampleTime += capture->mAudioDataByteSize / 4;
        }
        AudioQueueFreeBuffer(q, buffers[0]);
        AudioQueueDispose(q, true);
        d->sounds++;
    }
    return NULL;
}

static void twoDecoders(DPCase *c, const char *name) {
    if (!DPStep(c, name)) return;
    FWTry(c, name, ^{
        // Kept: a thread that never ends would read them.
        DPDecoder *d = calloc(2, sizeof *d);
        for (int i = 0; i < 2; i++) {
            pthread_t t;
            pthread_create(&t, NULL, decoderBody, &d[i]);
            pthread_detach(t);
        }
        for (int i = 0; i < 100 && (d[0].sounds < 40 || d[1].sounds < 40); i++) [NSThread sleepForTimeInterval:0.1];
        DPReport(c, name, d[0].sounds == 40 && d[1].sounds == 40, nil,
                 DPJObject(@"first", DPJInt(d[0].sounds), @"second", DPJInt(d[1].sounds), nil));
    });
}

DP_CASE(fw_audio_queue_offline, behaviour) {
    offlineRun(c, "fw.audioqueue.offline.own-thread", NULL, false);
    offlineRun(c, "fw.audioqueue.offline.own-thread.stop", NULL, true);
    offlineRun(c, "fw.audioqueue.offline.run-loop", CFRunLoopGetCurrent(), true);
    twoDecoders(c, "fw.audioqueue.offline.two-threads");
}
