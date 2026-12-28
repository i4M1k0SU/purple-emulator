// The audio hardware's values (device): what the audio session says of the
// rate, the I/O buffer, the latencies and the channels, through AVAudioSession
// and the C API of iPhone OS 2 that the games of the era asked, and what a
// RemoteIO unit is made with. iOS 9 on an iPhone 5 is one model's answer: what
// is compared is the form of each answer -- its status, its width, which
// properties there are -- and whether the answers agree with each other.
//
// Read before any other case uses audio (the files are run in the order of
// their names), and nothing set but, in one step, a preferred I/O buffer
// that is put back: no category is changed and nothing plays. The session is
// made active for that step only when no other app's audio is playing, and
// let go of with the others told. Lines fw.audiohw.<what>; the state the
// answers depend on -- the route's port types, whether other audio plays --
// is said with them.

#import <AVFAudio/AVAudioSession.h>
#import "fw_audio.h"

static AVAudioSession *audioSession(void) {
    DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    Class cls = NSClassFromString(@"AVAudioSession");
    return cls ? [cls sharedInstance] : nil;
}

static NSString *routeJSON(AVAudioSessionRouteDescription *r) {
    NSMutableArray *outs = [NSMutableArray array], *ins = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in r.outputs)
        [outs addObject:DPJObject(@"portType", DPJStr(p.portType), @"channels", DPJUInt(p.channels.count), nil)];
    for (AVAudioSessionPortDescription *p in r.inputs) [ins addObject:DPJStr(p.portType)];
    return DPJObject(@"outputs", DPJArray(outs), @"inputs", DPJArray(ins), nil);
}

static NSString *sessionValues(AVAudioSession *s) {
    return DPJObject(@"sampleRate", DPJDouble(s.sampleRate), @"preferredSampleRate", DPJDouble(s.preferredSampleRate),
                     @"IOBufferDuration", DPJDouble(s.IOBufferDuration),
                     @"preferredIOBufferDuration", DPJDouble(s.preferredIOBufferDuration),
                     @"outputLatency", DPJDouble(s.outputLatency), @"inputLatency", DPJDouble(s.inputLatency),
                     @"outputNumberOfChannels", DPJInt(s.outputNumberOfChannels),
                     @"maximumOutputNumberOfChannels", DPJInt(s.maximumOutputNumberOfChannels),
                     @"inputNumberOfChannels", DPJInt(s.inputNumberOfChannels),
                     @"inputAvailable", DPJBool(s.inputAvailable), nil);
}

// The C API first: what it says before AudioSessionInitialize, the two
// initialisations, then each property by its size and its value in a fence
// of the width its type has on the device.
typedef struct {
    const char *name;
    AudioSessionPropertyID id;
    int type; // 0 Float64, 1 Float32, 2 UInt32, 3 a CFString, 4 a CFDictionary, 5 a Float32 said by its form alone
} DPSessionProperty;

static const DPSessionProperty sessionProperties[] = {
    {"CurrentHardwareSampleRate", kAudioSessionProperty_CurrentHardwareSampleRate, 0},
    {"PreferredHardwareSampleRate", kAudioSessionProperty_PreferredHardwareSampleRate, 0},
    {"CurrentHardwareIOBufferDuration", kAudioSessionProperty_CurrentHardwareIOBufferDuration, 1},
    {"PreferredHardwareIOBufferDuration", kAudioSessionProperty_PreferredHardwareIOBufferDuration, 1},
    {"CurrentHardwareOutputLatency", kAudioSessionProperty_CurrentHardwareOutputLatency, 1},
    {"CurrentHardwareInputLatency", kAudioSessionProperty_CurrentHardwareInputLatency, 1},
    {"CurrentHardwareOutputNumberChannels", kAudioSessionProperty_CurrentHardwareOutputNumberChannels, 2},
    {"CurrentHardwareInputNumberChannels", kAudioSessionProperty_CurrentHardwareInputNumberChannels, 2},
    {"AudioInputAvailable", kAudioSessionProperty_AudioInputAvailable, 2},
    {"OtherAudioIsPlaying", kAudioSessionProperty_OtherAudioIsPlaying, 2},
    {"AudioCategory", kAudioSessionProperty_AudioCategory, 2},
    {"Mode", kAudioSessionProperty_Mode, 2},
    {"OverrideCategoryMixWithOthers", kAudioSessionProperty_OverrideCategoryMixWithOthers, 2},
    {"OverrideCategoryDefaultToSpeaker", kAudioSessionProperty_OverrideCategoryDefaultToSpeaker, 2},
    {"ServerDied", kAudioSessionProperty_ServerDied, 2},
    {"AudioRoute", kAudioSessionProperty_AudioRoute, 3},
    {"AudioRouteDescription", kAudioSessionProperty_AudioRouteDescription, 4},
    {"CurrentHardwareOutputVolume", kAudioSessionProperty_CurrentHardwareOutputVolume, 5},
    {"zzzz", 'zzzz', 2},
};

static NSString *sessionValue(const DPSessionProperty *p, const void *slot) {
    switch (p->type) {
    case 0: return DPJDouble(*(const Float64 *)slot);
    case 1: return DPJDouble(*(const Float32 *)slot);
    case 2: return DPJUInt(*(const UInt32 *)slot);
    case 5: {
        const Float32 v = *(const Float32 *)slot;
        return DPJStr(v >= 0 && v <= 1 ? @"between 0 and 1" : @"outside 0 and 1");
    }
    default: {
        CFTypeRef o = *(CFTypeRef const *)slot;
        if (!o || o == (CFTypeRef)(uintptr_t)0xA5A5A5A5) return @"null";
        NSString *out;
        if (CFGetTypeID(o) == CFStringGetTypeID()) out = DPJStr((__bridge NSString *)o);
        else if (CFGetTypeID(o) == CFDictionaryGetTypeID())
            out = FWJStrs([[(__bridge NSDictionary *)o allKeys] sortedArrayUsingSelector:@selector(compare:)]);
        else out = DPJStr(@"another type");
        // Not released: whether the answer is the caller's to release is
        // not the question, and a release too many would end the run.
        return out;
    }
    }
}

DP_CASE(fw_audio_session_c_api, device) {
    FWTry(c, "fw.audiohw.AudioSession.beforeInitialize", ^{
        Float64 rate = 0;
        UInt32 size = sizeof rate;
        const OSStatus st = AudioSessionGetProperty(kAudioSessionProperty_CurrentHardwareSampleRate, &size, &rate);
        DPReport(c, "fw.audiohw.AudioSession.beforeInitialize", st == noErr, DPHex(&rate, sizeof rate),
                 DPJObject(@"status", FWJStatus(st), @"size", DPJUInt(size), nil));
    });
    FWTry(c, "fw.audiohw.AudioSessionInitialize", ^{
        const OSStatus first = AudioSessionInitialize(NULL, NULL, NULL, NULL);
        const OSStatus second = AudioSessionInitialize(NULL, NULL, NULL, NULL);
        DPReport(c, "fw.audiohw.AudioSessionInitialize", first == noErr, nil,
                 DPJObject(@"first", FWJStatus(first), @"second", FWJStatus(second), nil));
    });
    for (size_t i = 0; i < sizeof sessionProperties / sizeof sessionProperties[0]; i++) {
        const DPSessionProperty *p = &sessionProperties[i];
        NSString *name = [NSString stringWithFormat:@"fw.audiohw.AudioSessionGetProperty.%s", p->name];
        FWTry(c, name.UTF8String, ^{
            UInt32 infoSize = 0;
            const OSStatus infoStatus = AudioSessionGetPropertySize(p->id, &infoSize);
            DPFence f;
            uint8_t *slot = DPFenceArm(&f);
            const UInt32 width = p->type == 0 ? 8 : 4;
            UInt32 size = width;
            const OSStatus st = AudioSessionGetProperty(p->id, &size, slot);
            const BOOL object = p->type == 3 || p->type == 4;
            NSString *bytes = object ? DPFencePointerHex(&f, width) : p->type == 5 ? nil : DPFenceHex(&f, width);
            DPReport(c, name.UTF8String, st == noErr, bytes,
                     DPJObject(@"sizeStatus", FWJStatus(infoStatus), @"sizeSaid", DPJUInt(infoSize), @"status", FWJStatus(st),
                               @"size", DPJUInt(size), @"value", st == noErr ? sessionValue(p, slot) : @"null", nil));
        });
    }
}

DP_CASE(fw_audio_session_objc, device) {
    AVAudioSession *s = audioSession();
    if (!s) {
        DPSkip(c, "fw.audiohw.AVAudioSession", "no AVAudioSession");
        return;
    }
    FWTry(c, "fw.audiohw.AVAudioSession.state", ^{
        DPReport(c, "fw.audiohw.AVAudioSession.state", YES, nil,
                 DPJObject(@"category", DPJStr(s.category), @"mode", DPJStr(s.mode),
                           @"categoryOptions", DPJUInt(s.categoryOptions), @"otherAudioPlaying", DPJBool(s.otherAudioPlaying),
                           @"secondaryAudioShouldBeSilencedHint", DPJBool(s.secondaryAudioShouldBeSilencedHint),
                           @"route", routeJSON(s.currentRoute), nil));
    });
    FWTry(c, "fw.audiohw.AVAudioSession.values", ^{
        DPReport(c, "fw.audiohw.AVAudioSession.values", YES, nil, sessionValues(s));
    });
}

// A RemoteIO unit as it is made, neither initialised nor started: the
// format of each side of each bus, the slice and which way is enabled.
static NSString *unitFormat(AudioUnit u, AudioUnitScope scope, AudioUnitElement bus) {
    AudioStreamBasicDescription a;
    memset(&a, 0xA5, sizeof a);
    UInt32 size = sizeof a;
    const OSStatus st = AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, scope, bus, &a, &size);
    return DPJObject(@"status", FWJStatus(st), @"size", DPJUInt(size), @"format", st == noErr ? FWJASBD(&a) : @"null", nil);
}

static NSString *unitUInt(AudioUnit u, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement bus) {
    UInt32 v = 0xA5A5A5A5, size = sizeof v;
    const OSStatus st = AudioUnitGetProperty(u, id, scope, bus, &v, &size);
    return DPJObject(@"status", FWJStatus(st), @"value", st == noErr ? DPJUInt(v) : @"null", nil);
}

DP_CASE(fw_remote_io_defaults, device) {
    FWTry(c, "fw.audiohw.RemoteIO.defaults", ^{
        AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent comp = AudioComponentFindNext(NULL, &d);
        AudioUnit u = NULL;
        const OSStatus made = comp ? AudioComponentInstanceNew(comp, &u) : -1;
        if (!u) {
            DPReport(c, "fw.audiohw.RemoteIO.defaults", NO, nil,
                     DPJObject(@"component", DPJBool(comp != NULL), @"status", FWJStatus(made), nil));
            return;
        }
        DPReport(c, "fw.audiohw.RemoteIO.defaults", YES, nil,
                 DPJObject(@"output.bus0", unitFormat(u, kAudioUnitScope_Output, 0),
                           @"input.bus0", unitFormat(u, kAudioUnitScope_Input, 0),
                           @"input.bus1", unitFormat(u, kAudioUnitScope_Input, 1),
                           @"output.bus1", unitFormat(u, kAudioUnitScope_Output, 1),
                           @"maximumFramesPerSlice", unitUInt(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0),
                           @"enableIO.output0", unitUInt(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0),
                           @"enableIO.input1", unitUInt(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1),
                           @"elementCount.output", unitUInt(u, kAudioUnitProperty_ElementCount, kAudioUnitScope_Output, 0),
                           @"elementCount.input", unitUInt(u, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 0),
                           nil));
        AudioComponentInstanceDispose(u);
    });
}

// The I/O buffer the session takes when 5 ms is preferred and it is made
// active: the preference put back and the session let go of afterwards, the
// others told. Not when another app plays, which an active session of the
// default category would stop.
DP_CASE(fw_audio_session_active, device) {
    AVAudioSession *s = audioSession();
    if (!s) {
        DPSkip(c, "fw.audiohw.active.preferredIOBufferDuration:0.005", "no AVAudioSession");
        return;
    }
    if (s.otherAudioPlaying) {
        DPSkip(c, "fw.audiohw.active.preferredIOBufferDuration:0.005", "another app's audio is playing");
        return;
    }
    if (!DPStep(c, "fw.audiohw.active.preferredIOBufferDuration:0.005")) return;
    FWTry(c, "fw.audiohw.active.preferredIOBufferDuration:0.005", ^{
        const NSTimeInterval before = s.preferredIOBufferDuration;
        NSError *setError = nil, *activeError = nil, *backError = nil, *offError = nil;
        const BOOL set = [s setPreferredIOBufferDuration:0.005 error:&setError];
        const BOOL active = [s setActive:YES error:&activeError];
        NSString *values = sessionValues(s);
        Float32 cDuration = 0;
        UInt32 size = sizeof cDuration;
        const OSStatus cStatus = AudioSessionGetProperty(kAudioSessionProperty_CurrentHardwareIOBufferDuration, &size, &cDuration);
        const BOOL back = [s setPreferredIOBufferDuration:before error:&backError];
        const BOOL off = [s setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&offError];
        DPReport(c, "fw.audiohw.active.preferredIOBufferDuration:0.005", set && active, nil,
                 DPJObject(@"set", DPJBool(set), @"setError", DPJInt(setError.code), @"active", DPJBool(active),
                           @"activeError", DPJInt(activeError.code), @"values", values,
                           @"cDuration", DPJObject(@"status", FWJStatus(cStatus), @"value", DPJDouble(cDuration), nil),
                           @"preferredBefore", DPJDouble(before), @"putBack", DPJBool(back), @"putBackError", DPJInt(backError.code),
                           @"inactive", DPJBool(off), @"inactiveError", DPJInt(offError.code), nil));
    });
}

// The I/O buffer the hardware runs at for each length an app may prefer, the
// session active throughout: whether it is the nearest power of two, and
// where one ends and the next begins.
DP_CASE(fw_audio_io_durations, device) {
    AVAudioSession *s = audioSession();
    if (!s) {
        DPSkip(c, "fw.audiohw.ioDurations", "no AVAudioSession");
        return;
    }
    if (s.otherAudioPlaying) {
        DPSkip(c, "fw.audiohw.ioDurations", "another app's audio is playing");
        return;
    }
    if (!DPStep(c, "fw.audiohw.ioDurations")) return;
    FWTry(c, "fw.audiohw.ioDurations", ^{
        static const double wanted[] = {0.001, 0.0029, 0.004, 0.005, 0.0058, 0.0065, 0.008,  0.009,
                                        0.01,  0.0116, 0.013, 0.016, 0.018,  0.02,   0.0232, 0.03,
                                        0.035, 0.04,   0.0464, 0.06, 0.08,   0.0929, 0.2,    0.5};
        const NSTimeInterval before = s.preferredIOBufferDuration;
        const BOOL active = [s setActive:YES error:NULL];
        const double rate = s.sampleRate, unasked = s.IOBufferDuration;
        NSMutableArray *got = [NSMutableArray array];
        for (size_t i = 0; i < sizeof wanted / sizeof wanted[0]; i++) {
            NSError *e = nil;
            const BOOL set = [s setPreferredIOBufferDuration:wanted[i] error:&e];
            [NSThread sleepForTimeInterval:0.1];
            [got addObject:DPJArray(@[ DPJDouble(wanted[i]), DPJBool(set), DPJInt(e.code), DPJDouble(s.preferredIOBufferDuration),
                                       DPJDouble(round(s.IOBufferDuration * rate * 10) / 10) ])];
        }
        [s setPreferredIOBufferDuration:before error:NULL];
        [s setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
        DPReport(c, "fw.audiohw.ioDurations", active, nil,
                 DPJObject(@"rate", DPJDouble(rate), @"unasked", DPJDouble(round(unasked * rate * 10) / 10),
                           @"wanted.set.error.preferred.frames", DPJArray(got), nil));
    });
}

// A format given to each side of a RemoteIO unit, the hardware's own among
// them (bus 0's output, bus 1's input), and what that side says afterwards.
DP_CASE(fw_remote_io_set_format, device) {
    static const struct { const char *name; AudioUnitScope scope; AudioUnitElement bus; } sides[] = {
        {"input.bus0", kAudioUnitScope_Input, 0}, {"output.bus0", kAudioUnitScope_Output, 0},
        {"input.bus1", kAudioUnitScope_Input, 1}, {"output.bus1", kAudioUnitScope_Output, 1}};
    AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
    for (int enabled = 0; enabled < 2; enabled++) {
        for (size_t i = 0; i < sizeof sides / sizeof sides[0]; i++) {
            NSString *name = [NSString stringWithFormat:@"fw.audiohw.RemoteIO.setFormat.%s%s", sides[i].name,
                                                        enabled ? ".inputEnabled" : ""];
            const AudioUnitScope scope = sides[i].scope;
            const AudioUnitElement bus = sides[i].bus;
            FWTry(c, name.UTF8String, ^{
                AudioUnit u = NULL;
                AudioComponentInstanceNew(AudioComponentFindNext(NULL, &d), &u);
                if (!u) {
                    DPSkip(c, name.UTF8String, "no RemoteIO unit");
                    return;
                }
                const UInt32 on = 1;
                const OSStatus en = enabled ? AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                                   &on, sizeof on) : noErr;
                AudioStreamBasicDescription want = {22050, kAudioFormatLinearPCM,
                                                    kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
                const OSStatus set = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, scope, bus, &want, sizeof want);
                NSString *after = unitFormat(u, scope, bus);
                const OSStatus made = AudioUnitInitialize(u);
                NSString *initialized = unitFormat(u, scope, bus);
                AudioUnitUninitialize(u);
                AudioComponentInstanceDispose(u);
                DPReport(c, name.UTF8String, set == noErr, nil,
                         DPJObject(@"enable", FWJStatus(en), @"set", FWJStatus(set), @"after", after, @"initialize", FWJStatus(made),
                                   @"initialized", initialized, nil));
            });
        }
    }
}

// A converter unit whose input is IMA4: whether it takes the format, and what
// its render callback is told -- the frames or packets asked for, and the
// buffer it is given -- when 1024 frames are rendered out of it.
typedef struct {
    int calls;
    UInt32 asked[4], buffers[4], bytes[4], channels[4];
    BOOL given[4];
} DPPacketAsks;

static OSStatus packetInput(void *user, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *when, UInt32 bus,
                            UInt32 frames, AudioBufferList *io) {
    DPPacketAsks *a = user;
    if (a->calls < 4) {
        a->asked[a->calls] = frames;
        a->buffers[a->calls] = io ? io->mNumberBuffers : 0;
        a->bytes[a->calls] = io && io->mNumberBuffers ? io->mBuffers[0].mDataByteSize : 0;
        a->channels[a->calls] = io && io->mNumberBuffers ? io->mBuffers[0].mNumberChannels : 0;
        a->given[a->calls] = io && io->mNumberBuffers && io->mBuffers[0].mData;
    }
    a->calls++;
    for (UInt32 i = 0; io && i < io->mNumberBuffers; i++)
        if (io->mBuffers[i].mData) memset(io->mBuffers[i].mData, 0, io->mBuffers[i].mDataByteSize);
    return noErr;
}

DP_CASE(fw_converter_unit_packets, device) {
    AudioComponentDescription d = {kAudioUnitType_FormatConverter, kAudioUnitSubType_AUConverter, kAudioUnitManufacturer_Apple, 0, 0};
    for (UInt32 channels = 1; channels <= 2; channels++) {
        NSString *name = [NSString stringWithFormat:@"fw.audiohw.AUConverter.IMA4.%uch", (unsigned)channels];
        if (!DPStep(c, name.UTF8String)) continue;
        FWTry(c, name.UTF8String, ^{
            AudioUnit u = NULL;
            AudioComponentInstanceNew(AudioComponentFindNext(NULL, &d), &u);
            if (!u) {
                DPSkip(c, name.UTF8String, "no converter unit");
                return;
            }
            AudioStreamBasicDescription ima = {44100, kAudioFormatAppleIMA4, 0, 34 * channels, 64, 0, channels, 0, 0};
            AudioStreamBasicDescription pcm = {44100, kAudioFormatLinearPCM,
                                               kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
            const OSStatus in = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &ima, sizeof ima);
            const OSStatus out = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &pcm, sizeof pcm);
            NSString *after = unitFormat(u, kAudioUnitScope_Input, 0);
            DPPacketAsks asks;
            memset(&asks, 0, sizeof asks);
            AURenderCallbackStruct cb = {packetInput, &asks};
            const OSStatus callback = AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
            const OSStatus made = AudioUnitInitialize(u);
            OSStatus rendered = -1;
            // Only where the unit took the packets: otherwise it is a render of samples.
            if (in == noErr && made == noErr) {
                static int16_t samples[2048];
                AudioBufferList list = {1, {{2, sizeof samples, samples}}};
                AudioTimeStamp at;
                memset(&at, 0, sizeof at);
                at.mFlags = kAudioTimeStampSampleTimeValid;
                AudioUnitRenderActionFlags flags = 0;
                rendered = AudioUnitRender(u, &flags, &at, 0, 1024, &list);
            }
            NSMutableArray *told = [NSMutableArray array];
            for (int i = 0; i < asks.calls && i < 4; i++)
                [told addObject:DPJArray(@[ DPJUInt(asks.asked[i]), DPJUInt(asks.buffers[i]), DPJUInt(asks.bytes[i]),
                                            DPJUInt(asks.channels[i]), DPJBool(asks.given[i]) ])];
            AudioUnitUninitialize(u);
            AudioComponentInstanceDispose(u);
            DPReport(c, name.UTF8String, in == noErr, nil,
                     DPJObject(@"input", FWJStatus(in), @"output", FWJStatus(out), @"after", after, @"callback", FWJStatus(callback),
                               @"initialize", FWJStatus(made), @"render", FWJStatus(rendered), @"calls", DPJInt(asks.calls),
                               @"asked.buffers.bytes.channels.given", DPJArray(told), nil));
        });
    }
}
