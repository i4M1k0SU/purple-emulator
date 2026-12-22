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
