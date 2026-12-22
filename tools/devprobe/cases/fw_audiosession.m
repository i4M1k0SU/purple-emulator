// The audio session's C API in a process that never called
// AudioSessionInitialize, and the rate it plays at (behaviour). Each case is
// a DP_ALONE_CASE: it runs only when a launch asks for it by name, and as the
// one case of that launch, since what it asks is the state a process starts
// in and each step changes it for good. Lines fw.audiosession.<case>.<what>.
//
// fw.audiosession.implicit.froma / .fromb: whether AVAudioSession, which the
// games of iOS 4 began with, made the C API's session as
// AudioSessionInitialize does. iOS 9 answers '!ini' to a property asked
// before AudioSessionInitialize (fw.audiohw.AudioSession.beforeInitialize);
// a game that set its category through AVAudioSession and then asked the C
// API took that '!ini' for a failure. Each property is asked at each stage
// -- (a) nothing done, (b) +[AVAudioSession sharedInstance], (c)
// -setCategory:AVAudioSessionCategoryPlayback, (d) -setActive:YES, and (d)
// again a second later -- by AudioSessionGetPropertySize and
// AudioSessionGetProperty, and the category is written through
// AudioSessionSetProperty, the one the stage already has, so that it
// changes nothing where it is taken. .fromb is the same from (b), in case
// asking at (a) was what changed (b). At the end: AVAudioSession's own
// answers, AudioSessionInitialize, every property once more, and the
// session let go of. AVFoundation is loaded before (a), as an app that
// links it has it from its launch.
//
// fw.audiosession.rate.c / .objc: what the rate is once a rate is
// preferred. Purple Emulator remembered the preferred rate ('hwsr') and
// answered the current one ('chsr') from the host's session, so a speech
// recogniser that prefers 16000 and checks the current rate read 48000 and
// failed; it answers by the device's lines now (docs/audio.md). Under
// PlayAndRecord and then MediaPlayback (Playback), each of 16000, 8000 and
// 22050 is preferred, the session made active and let go of, and then, the
// session active, 16000 and 44100 are preferred; the current and preferred
// rates are read after each step, and a second later after each that makes
// the session active or prefers a rate while it is. .c does it through the C
// API after AudioSessionInitialize, .objc through -setPreferredSampleRate:
// (iOS 6) and reads -sampleRate and -preferredSampleRate, each with the
// other API's answers beside. PlayAndRecord may make the system ask for the
// microphone; recordPermission says what it was.
//
// The property identifiers are AudioSession.h's: 'acat' the category,
// 'choc' and 'chic' the output's and the input's channels, 'aiav' whether
// there is an input, 'colt' the output's latency, 'iobd' the preferred I/O
// buffer, 'rout' the route (a CFString, said by its type alone).

#import <AVFAudio/AVAudioSession.h>
#import "fw_audio.h"

typedef struct {
    const char *name;
    AudioSessionPropertyID id;
    int type;  // 0 Float64, 1 Float32, 2 UInt32, 3 a four-character code, 4 a reference
} ASProperty;

static const ASProperty kProperties[] = {
    {"othr", kAudioSessionProperty_OtherAudioIsPlaying, 2},
    {"chsr", kAudioSessionProperty_CurrentHardwareSampleRate, 0},
    {"hwsr", kAudioSessionProperty_PreferredHardwareSampleRate, 0},
    {"acat", kAudioSessionProperty_AudioCategory, 3},
    {"choc", kAudioSessionProperty_CurrentHardwareOutputNumberChannels, 2},
    {"chic", kAudioSessionProperty_CurrentHardwareInputNumberChannels, 2},
    {"aiav", kAudioSessionProperty_AudioInputAvailable, 2},
    {"rout", kAudioSessionProperty_AudioRoute, 4},
    {"colt", kAudioSessionProperty_CurrentHardwareOutputLatency, 1},
    {"iobd", kAudioSessionProperty_PreferredHardwareIOBufferDuration, 1},
};

// The categories by the values of AVFoundation's constants, which this app
// does not link (see build.py).
static NSString *const kPlayback = @"AVAudioSessionCategoryPlayback";
static NSString *const kPlayAndRecord = @"AVAudioSessionCategoryPlayAndRecord";

static AVAudioSession *audioSession(void) {
    Class cls = NSClassFromString(@"AVAudioSession");
    return cls ? [cls sharedInstance] : nil;
}

static NSString *errorCode(NSError *e) { return DPJInt(e ? e.code : 0); }

// One property: its size, then its value in a fence of its width.
static void askProperty(DPCase *c, NSString *prefix, const ASProperty *p) {
    NSString *name = [prefix stringByAppendingFormat:@".AudioSessionGetProperty.%s", p->name];
    FWTry(c, name.UTF8String, ^{
        UInt32 sizeSaid = 0;
        const OSStatus sizeStatus = AudioSessionGetPropertySize(p->id, &sizeSaid);
        DPFence f;
        uint8_t *slot = DPFenceArm(&f);
        const UInt32 width = p->type == 0 ? 8 : 4;
        UInt32 size = width;
        const OSStatus st = AudioSessionGetProperty(p->id, &size, slot);
        NSString *value = @"null";
        if (st == noErr) {
            switch (p->type) {
            case 0: value = DPJDouble(*(const Float64 *)slot); break;
            case 1: value = DPJDouble(*(const Float32 *)slot); break;
            case 2: value = DPJUInt(*(const UInt32 *)slot); break;
            case 3: value = FWJStatus(*(const int32_t *)slot); break;
            default: {
                // Not released, as fw_audio_hardware.m does not: whose it is
                // to release is not the question.
                CFTypeRef o = *(CFTypeRef const *)slot;
                value = DPJStr(!o || o == (CFTypeRef)(uintptr_t)0xA5A5A5A5 ? @"none"
                               : CFGetTypeID(o) == CFStringGetTypeID() ? @"CFString"
                                                                       : @"another type");
            }
            }
        }
        DPReport(c, name.UTF8String, st == noErr, p->type == 4 ? DPFencePointerHex(&f, width) : DPFenceHex(&f, width),
                 DPJObject(@"sizeStatus", FWJStatus(sizeStatus), @"sizeSaid", DPJUInt(sizeSaid),
                           @"status", FWJStatus(st), @"size", DPJUInt(size), @"value", value, nil));
    });
}

static void askEveryProperty(DPCase *c, NSString *prefix) {
    for (size_t i = 0; i < sizeof kProperties / sizeof kProperties[0]; i++) askProperty(c, prefix, &kProperties[i]);
}

// The category written through the C API: the one the stage has already.
static void writeCategory(DPCase *c, NSString *prefix, UInt32 category) {
    NSString *name = [prefix stringByAppendingString:@".AudioSessionSetProperty.acat"];
    FWTry(c, name.UTF8String, ^{
        UInt32 v = category;
        const OSStatus st = AudioSessionSetProperty(kAudioSessionProperty_AudioCategory, sizeof v, &v);
        DPReport(c, name.UTF8String, st == noErr, nil,
                 DPJObject(@"wrote", FWJStatus((int32_t)category), @"status", FWJStatus(st), nil));
    });
}

static NSString *sessionState(AVAudioSession *s) {
    if (!s) return @"null";
    return DPJObject(@"category", DPJStr(s.category), @"sampleRate", DPJDouble(s.sampleRate),
                     @"preferredSampleRate", DPJDouble(s.preferredSampleRate),
                     @"IOBufferDuration", DPJDouble(s.IOBufferDuration),
                     @"outputNumberOfChannels", DPJInt(s.outputNumberOfChannels),
                     @"otherAudioPlaying", DPJBool(s.otherAudioPlaying),
                     @"recordPermission", FWJStatus((int32_t)s.recordPermission), nil);
}

static void implicitFrom(DPCase *c, BOOL fromA) {
    NSString *base = fromA ? @"fw.audiosession.implicit.froma" : @"fw.audiosession.implicit.fromb";
    const BOOL loaded = DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    if (!loaded || !NSClassFromString(@"AVAudioSession")) {
        DPSkip(c, base.UTF8String, "no AVAudioSession");
        return;
    }
    if (fromA) {
        askEveryProperty(c, [base stringByAppendingString:@".a"]);
        writeCategory(c, [base stringByAppendingString:@".a"], kAudioSessionCategory_SoloAmbientSound);
    }
    __block AVAudioSession *s = nil;
    NSString *b = [base stringByAppendingString:@".b"];
    FWTry(c, [b stringByAppendingString:@".sharedInstance"].UTF8String, ^{
        s = audioSession();
        DPReport(c, [b stringByAppendingString:@".sharedInstance"].UTF8String, s != nil, nil,
                 DPJObject(@"made", DPJBool(s != nil), nil));
    });
    askEveryProperty(c, b);
    writeCategory(c, b, kAudioSessionCategory_SoloAmbientSound);

    NSString *cc = [base stringByAppendingString:@".c"];
    FWTry(c, [cc stringByAppendingString:@".setCategory:Playback"].UTF8String, ^{
        NSError *e = nil;
        const BOOL ok = [s setCategory:kPlayback error:&e];
        DPReport(c, [cc stringByAppendingString:@".setCategory:Playback"].UTF8String, ok, nil,
                 DPJObject(@"returned", DPJBool(ok), @"error", errorCode(e), nil));
    });
    askEveryProperty(c, cc);
    writeCategory(c, cc, kAudioSessionCategory_MediaPlayback);

    NSString *d = [base stringByAppendingString:@".d"];
    FWTry(c, [d stringByAppendingString:@".setActive:YES"].UTF8String, ^{
        NSError *e = nil;
        const BOOL ok = [s setActive:YES error:&e];
        DPReport(c, [d stringByAppendingString:@".setActive:YES"].UTF8String, ok, nil,
                 DPJObject(@"returned", DPJBool(ok), @"error", errorCode(e), nil));
    });
    askEveryProperty(c, d);
    writeCategory(c, d, kAudioSessionCategory_MediaPlayback);

    DPAfter(c, 1.0, ^{
        askEveryProperty(c, [d stringByAppendingString:@".later"]);
        NSString *end = [base stringByAppendingString:@".end"];
        DPReport(c, [end stringByAppendingString:@".AVAudioSession"].UTF8String, s != nil, nil, sessionState(s));
        const OSStatus init = AudioSessionInitialize(NULL, NULL, NULL, NULL);
        DPReport(c, [end stringByAppendingString:@".AudioSessionInitialize"].UTF8String, init == noErr, nil,
                 DPJObject(@"status", FWJStatus(init), nil));
        askEveryProperty(c, end);
        NSError *e = nil;
        const BOOL off = [s setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&e];
        DPReport(c, [end stringByAppendingString:@".setActive:NO"].UTF8String, off, nil,
                 DPJObject(@"returned", DPJBool(off), @"error", errorCode(e), nil));
    });
}

DP_ALONE_CASE(fw_audiosession_implicit_froma, behaviour) { implicitFrom(c, YES); }

DP_ALONE_CASE(fw_audiosession_implicit_fromb, behaviour) { implicitFrom(c, NO); }

// ------------------------------------------------------------------ rates

// A step: [name, the thing done (returning what came of it as JSON, and
// whether it did what it was asked), whether to read again a second later].
typedef NSString * (^ASDo)(BOOL *ok);
typedef NSString * (^ASRead)(void);

static NSArray *step(NSString *name, BOOL later, ASDo act) { return @[ name, [act copy], @(later) ]; }

// The steps one after another on the main queue: each line says what was
// done, the state read right after it and, for a step that asks, a second
// later.
static void runSteps(DPCase *c, NSArray *steps, NSUInteger i, ASRead read) {
    for (; i < steps.count; i++) {
        NSArray *s = steps[i];
        NSString *name = s[0];
        ASDo act = s[1];
        BOOL ok = NO;
        NSString *did = nil, *now = nil;
        @try {
            @autoreleasepool {
                did = act(&ok);
                now = read();
            }
        } @catch (NSException *e) {
            DPReport(c, name.UTF8String, NO, nil,
                     DPJObject(@"exception", DPJStr(e.name), @"reason", FWJMasked(e.reason), nil));
            continue;
        }
        if (![s[2] boolValue]) {
            DPReport(c, name.UTF8String, ok, nil, DPJObject(@"did", did, @"now", now, nil));
            continue;
        }
        const BOOL wasOk = ok;
        DPAfter(c, 1.0, ^{
            DPReport(c, name.UTF8String, wasOk, nil, DPJObject(@"did", did, @"now", now, @"later", read(), nil));
            runSteps(c, steps, i + 1, read);
        });
        return;
    }
}

static NSString *cRate(AudioSessionPropertyID id) {
    Float64 v = 0;
    UInt32 size = sizeof v;
    const OSStatus st = AudioSessionGetProperty(id, &size, &v);
    return DPJObject(@"status", FWJStatus(st), @"value", st == noErr ? DPJDouble(v) : @"null", nil);
}

static NSString *cRates(void) {
    return DPJObject(@"chsr", cRate(kAudioSessionProperty_CurrentHardwareSampleRate),
                     @"hwsr", cRate(kAudioSessionProperty_PreferredHardwareSampleRate), nil);
}

static NSString *objcRates(AVAudioSession *s) {
    if (!s) return @"null";
    return DPJObject(@"sampleRate", DPJDouble(s.sampleRate), @"preferredSampleRate", DPJDouble(s.preferredSampleRate),
                     @"category", DPJStr(s.category), @"recordPermission", FWJStatus((int32_t)s.recordPermission),
                     nil);
}

static const Float64 kRates[] = {16000.0, 8000.0, 22050.0};
static const Float64 kRatesWhileActive[] = {16000.0, 44100.0};

DP_ALONE_CASE(fw_audiosession_rate_c, behaviour) {
    DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    NSString *base = @"fw.audiosession.rate.c";
    ASRead read = ^NSString * {
        return DPJObject(@"c", cRates(), @"objc", objcRates(audioSession()), nil);
    };
    ASDo (^setActive)(Boolean) = ^ASDo(Boolean active) {
        return ^NSString *(BOOL *ok) {
            const OSStatus st = AudioSessionSetActive(active);
            *ok = st == noErr;
            return DPJObject(@"status", FWJStatus(st), nil);
        };
    };
    ASDo (^prefer)(Float64) = ^ASDo(Float64 rate) {
        return ^NSString *(BOOL *ok) {
            Float64 v = rate;
            const OSStatus st = AudioSessionSetProperty(kAudioSessionProperty_PreferredHardwareSampleRate, sizeof v, &v);
            *ok = st == noErr;
            return DPJObject(@"status", FWJStatus(st), nil);
        };
    };
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:step([base stringByAppendingString:@".AudioSessionInitialize"], NO, ^NSString *(BOOL *ok) {
               const OSStatus st = AudioSessionInitialize(NULL, NULL, NULL, NULL);
               *ok = st == noErr;
               return DPJObject(@"status", FWJStatus(st), nil);
           })];
    const struct {
        const char *name;
        UInt32 category;
    } categories[] = {{"PlayAndRecord", kAudioSessionCategory_PlayAndRecord},
                      {"MediaPlayback", kAudioSessionCategory_MediaPlayback}};
    for (size_t k = 0; k < 2; k++) {
        NSString *cat = [base stringByAppendingFormat:@".%s", categories[k].name];
        const UInt32 category = categories[k].category;
        [steps addObject:step([cat stringByAppendingString:@".category"], NO, ^NSString *(BOOL *ok) {
                   UInt32 v = category;
                   const OSStatus st = AudioSessionSetProperty(kAudioSessionProperty_AudioCategory, sizeof v, &v);
                   *ok = st == noErr;
                   return DPJObject(@"wrote", FWJStatus((int32_t)category), @"status", FWJStatus(st), nil);
               })];
        for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; r++) {
            NSString *at = [cat stringByAppendingFormat:@".hwsr:%.0f", kRates[r]];
            [steps addObject:step(at, NO, prefer(kRates[r]))];
            [steps addObject:step([at stringByAppendingString:@".active"], YES, setActive(true))];
            [steps addObject:step([at stringByAppendingString:@".inactive"], NO, setActive(false))];
        }
        NSString *active = [cat stringByAppendingString:@".whileActive"];
        [steps addObject:step([active stringByAppendingString:@".active"], YES, setActive(true))];
        for (size_t r = 0; r < sizeof kRatesWhileActive / sizeof kRatesWhileActive[0]; r++)
            [steps addObject:step([active stringByAppendingFormat:@".hwsr:%.0f", kRatesWhileActive[r]], YES,
                                  prefer(kRatesWhileActive[r]))];
        [steps addObject:step([active stringByAppendingString:@".inactive"], NO, setActive(false))];
    }
    runSteps(c, steps, 0, read);
}

DP_ALONE_CASE(fw_audiosession_rate_objc, behaviour) {
    DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    NSString *base = @"fw.audiosession.rate.objc";
    AVAudioSession *s = audioSession();
    if (!s) {
        DPSkip(c, base.UTF8String, "no AVAudioSession");
        return;
    }
    ASRead read = ^NSString * {
        return DPJObject(@"objc", objcRates(s), @"c", cRates(), nil);
    };
    ASDo (^setActive)(BOOL) = ^ASDo(BOOL active) {
        return ^NSString *(BOOL *ok) {
            NSError *e = nil;
            *ok = [s setActive:active error:&e];
            return DPJObject(@"returned", DPJBool(*ok), @"error", errorCode(e), nil);
        };
    };
    ASDo (^prefer)(double) = ^ASDo(double rate) {
        return ^NSString *(BOOL *ok) {
            NSError *e = nil;
            *ok = [s setPreferredSampleRate:rate error:&e];
            return DPJObject(@"returned", DPJBool(*ok), @"error", errorCode(e), nil);
        };
    };
    NSMutableArray *steps = [NSMutableArray array];
    const struct {
        const char *name;
        __unsafe_unretained NSString *category;
    } categories[] = {{"PlayAndRecord", kPlayAndRecord}, {"Playback", kPlayback}};
    for (size_t k = 0; k < 2; k++) {
        NSString *cat = [base stringByAppendingFormat:@".%s", categories[k].name];
        NSString *category = categories[k].category;
        [steps addObject:step([cat stringByAppendingString:@".setCategory"], NO, ^NSString *(BOOL *ok) {
                   NSError *e = nil;
                   *ok = [s setCategory:category error:&e];
                   return DPJObject(@"returned", DPJBool(*ok), @"error", errorCode(e), nil);
               })];
        for (size_t r = 0; r < sizeof kRates / sizeof kRates[0]; r++) {
            NSString *at = [cat stringByAppendingFormat:@".setPreferredSampleRate:%.0f", kRates[r]];
            [steps addObject:step(at, NO, prefer(kRates[r]))];
            [steps addObject:step([at stringByAppendingString:@".active"], YES, setActive(YES))];
            [steps addObject:step([at stringByAppendingString:@".inactive"], NO, setActive(NO))];
        }
        NSString *active = [cat stringByAppendingString:@".whileActive"];
        [steps addObject:step([active stringByAppendingString:@".active"], YES, setActive(YES))];
        for (size_t r = 0; r < sizeof kRatesWhileActive / sizeof kRatesWhileActive[0]; r++)
            [steps addObject:step([active stringByAppendingFormat:@".setPreferredSampleRate:%.0f", kRatesWhileActive[r]],
                                  YES, prefer(kRatesWhileActive[r]))];
        [steps addObject:step([active stringByAppendingString:@".inactive"], NO, setActive(NO))];
    }
    runSteps(c, steps, 0, read);
}
