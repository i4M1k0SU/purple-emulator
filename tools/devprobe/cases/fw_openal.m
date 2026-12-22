// OpenAL's answers (behaviour): what iOS's own OpenAL says to opening and
// closing a device, to contexts, to its strings and extensions, to how many
// sources there may be, and to a buffer filled in each form -- among them the
// two steps of m32run --aldiff's script that iOS's framework had not been
// asked (tests/data/aldiff-ios-27.2.txt, class a: "buffer data/a buffer
// attached, filled in format 0" and "...filled with no bytes"), written there
// as macOS's answer.
//
// Nothing plays: the listener's gain is 0 from the moment the context is
// current, no source is played, and the context and the device are let go
// of at the end. Opening the device makes the app's audio session active,
// which in the default category stops another app's audio: the case is not
// asked while another app plays, and the session is let go of afterwards,
// the others told. The calls that may end the process on a system that does
// not check them -- a second device opened while one is, a context of no
// device, the current context destroyed, a device closed under its context --
// are steps of their own. A device of a name there is none of is asked last
// of all OpenAL's cases, in a case of its own (fw_openal_no_such_device in
// cases/fw_openal_rules.m): on iOS 9.0.2 it opened, and the process ended
// before this case's next line, in every run, and nothing after it was
// measured.
//
// Lines fw.openal.<what>; an AL error is said as alGetError's number after
// the call ("e"), an ALC error as alcGetError's ("ce"), as the script says
// them.

#import "fw_openal.h"

static NSString *alString(const ALchar *s) { return s ? DPJCStr((const char *)s) : @"null"; }

// A list of strings ended by an empty one, as ALC_DEVICE_SPECIFIER of no
// device is.
static NSString *alcList(const ALCchar *s) {
    if (!s) return @"null";
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < 8 && *s; i++) {
        [out addObject:DPJCStr((const char *)s)];
        s += strlen((const char *)s) + 1;
    }
    return DPJArray(out);
}

static NSString *attributes(ALCdevice *dev) {
    ALCint size = -1;
    alcGetIntegerv(dev, ALC_ATTRIBUTES_SIZE, 1, &size);
    const ALCenum sizeError = alcGetError(dev);
    NSMutableArray *all = [NSMutableArray array];
    if (size > 0 && size < 64) {
        ALCint values[64];
        memset(values, 0xA5, sizeof values);
        alcGetIntegerv(dev, ALC_ALL_ATTRIBUTES, size, values);
        for (ALCint i = 0; i < size; i++) [all addObject:DPJInt(values[i])];
    }
    const ALCenum allError = alcGetError(dev);
    return DPJObject(@"size", DPJInt(size), @"sizeCe", DPJHex32(sizeError), @"all", DPJArray(all), @"allCe", DPJHex32(allError), nil);
}

// A buffer's four properties, each with the error its getter raised.
static NSString *bufferInfo(ALuint b) {
    const ALenum props[] = {AL_FREQUENCY, AL_BITS, AL_CHANNELS, AL_SIZE};
    NSString *const names[] = {@"frequency", @"bits", @"channels", @"size"};
    NSMutableString *out = [NSMutableString stringWithString:@"{"];
    for (int i = 0; i < 4; i++) {
        ALint v = (ALint)0xA5A5A5A5;
        alGetBufferi(b, props[i], &v);
        const ALenum e = alGetError();
        [out appendFormat:@"%@%@:{\"value\":%@,\"e\":%@}", i ? @"," : @"", DPJStr(names[i]),
                          v == (ALint)0xA5A5A5A5 ? @"\"untouched\"" : DPJInt(v), DPJHex32(e)];
    }
    [out appendString:@"}"];
    return out;
}

static uint8_t silence[44100];

static void answers(DPCase *c);

DP_CASE(fw_openal_answers, behaviour) {
    if (FWALSession().otherAudioPlaying) {
        DPSkip(c, "fw.openal", "another app's audio is playing");
        return;
    }
    answers(c);
    NSError *e = nil;
    const BOOL off = FWALLetGo(&e);
    DPReport(c, "fw.openal.sessionLetGo", YES, nil, DPJObject(@"inactive", DPJBool(off), @"error", DPJInt(e.code), nil));
}

static void answers(DPCase *c) {
    alGetError();
    FWTry(c, "fw.openal.alcGetString.noDevice", ^{
        const ALCchar *def = alcGetString(NULL, ALC_DEFAULT_DEVICE_SPECIFIER);
        NSString *defJSON = alString(def);
        NSString *list = alcList(alcGetString(NULL, ALC_DEVICE_SPECIFIER));
        NSString *ext = alString(alcGetString(NULL, ALC_EXTENSIONS));
        DPReport(c, "fw.openal.alcGetString.noDevice", def != NULL, nil,
                 DPJObject(@"DEFAULT_DEVICE_SPECIFIER", defJSON, @"DEVICE_SPECIFIER", list, @"EXTENSIONS", ext,
                           @"ce", DPJHex32(alcGetError(NULL)), nil));
    });
    // The device of no such name is asked in fw_openal_no_such_device, after
    // every other OpenAL case (see above).
    ALCdevice *dev = alcOpenDevice(NULL);
    DPReport(c, "fw.openal.alcOpenDevice:NULL", dev != NULL, nil,
             DPJObject(@"device", DPJBool(dev != NULL), @"ce", DPJHex32(alcGetError(dev)), nil));
    if (!dev) return;
    // A step of its own: a second device, if the system gives one, is closed
    // while the first is open, and on iOS 9.0.2 the process ended in the close
    // of the device of no such name or in the open after it.
    if (DPStep(c, "fw.openal.alcOpenDevice.second")) {
        FWTry(c, "fw.openal.alcOpenDevice.second", ^{
            ALCdevice *second = alcOpenDevice(NULL);
            const ALCenum ceNone = alcGetError(NULL), ceFirst = alcGetError(dev);
            DPReport(c, "fw.openal.alcOpenDevice.second", YES, nil,
                     DPJObject(@"device", DPJBool(second != NULL), @"sameAsFirst", DPJBool(second == dev),
                               @"ce.NULL", DPJHex32(ceNone), @"ce.first", DPJHex32(ceFirst), nil));
            if (second && second != dev) alcCloseDevice(second);
        });
    }
    FWTry(c, "fw.openal.device", ^{
        ALCint major = -1, minor = -1;
        alcGetIntegerv(dev, ALC_MAJOR_VERSION, 1, &major);
        alcGetIntegerv(dev, ALC_MINOR_VERSION, 1, &minor);
        DPReport(c, "fw.openal.device", YES, nil,
                 DPJObject(@"DEVICE_SPECIFIER", alString(alcGetString(dev, ALC_DEVICE_SPECIFIER)),
                           @"EXTENSIONS", alString(alcGetString(dev, ALC_EXTENSIONS)),
                           @"major", DPJInt(major), @"minor", DPJInt(minor),
                           @"attributesBeforeAContext", attributes(dev),
                           @"ALC_EXT_CAPTURE", DPJBool(alcIsExtensionPresent(dev, "ALC_EXT_CAPTURE")),
                           @"ALC_ENUMERATION_EXT", DPJBool(alcIsExtensionPresent(dev, "ALC_ENUMERATION_EXT")),
                           @"ce", DPJHex32(alcGetError(dev)), nil));
    });
    if (DPStep(c, "fw.openal.alcCreateContext:noDevice")) {
        FWTry(c, "fw.openal.alcCreateContext:noDevice", ^{
            ALCcontext *none = alcCreateContext(NULL, NULL);
            DPReport(c, "fw.openal.alcCreateContext:noDevice", none == NULL, nil,
                     DPJObject(@"context", DPJBool(none != NULL), @"ce", DPJHex32(alcGetError(NULL)), nil));
            if (none) alcDestroyContext(none);
        });
    }
    const ALCint attrs[] = {ALC_FREQUENCY, 22050, 0};
    ALCcontext *ctx = alcCreateContext(dev, attrs);
    const ALCenum createError = alcGetError(dev);
    const ALCboolean made = ctx ? alcMakeContextCurrent(ctx) : ALC_FALSE;
    alListenerf(AL_GAIN, 0);
    FWTry(c, "fw.openal.alcCreateContext:frequency22050", ^{
        DPReport(c, "fw.openal.alcCreateContext:frequency22050", ctx != NULL && made, nil,
                 DPJObject(@"context", DPJBool(ctx != NULL), @"ce", DPJHex32(createError), @"current", DPJInt(made),
                           @"isCurrent", DPJBool(alcGetCurrentContext() == ctx),
                           @"contextsDevice", DPJBool(ctx && alcGetContextsDevice(ctx) == dev),
                           @"attributes", attributes(dev), nil));
    });
    if (!ctx) {
        alcCloseDevice(dev);
        return;
    }
    alGetError();
    FWTry(c, "fw.openal.alGetString", ^{
        NSString *vendor = alString(alGetString(AL_VENDOR));
        NSString *renderer = alString(alGetString(AL_RENDERER));
        NSString *version = alString(alGetString(AL_VERSION));
        NSString *extensions = alString(alGetString(AL_EXTENSIONS));
        const ALenum e = alGetError();
        const ALchar *bad = alGetString(0x1234);
        const ALenum badE = alGetError();
        DPReport(c, "fw.openal.alGetString", YES, nil,
                 DPJObject(@"VENDOR", vendor, @"RENDERER", renderer, @"VERSION", version, @"EXTENSIONS", extensions,
                           @"e", DPJHex32(e), @"0x1234", alString(bad), @"0x1234.e", DPJHex32(badE),
                           @"AL_EXT_float32", DPJBool(alIsExtensionPresent("AL_EXT_float32")),
                           @"enum.AL_FORMAT_MONO_FLOAT32", DPJHex32((uint32_t)alGetEnumValue("AL_FORMAT_MONO_FLOAT32")),
                           @"enum.AL_FORMAT_STEREO_FLOAT32", DPJHex32((uint32_t)alGetEnumValue("AL_FORMAT_STEREO_FLOAT32")),
                           nil));
        alGetError();
    });
    FWTry(c, "fw.openal.procAddresses", ^{
        NSMutableArray *found = [NSMutableArray array];
        for (NSString *n in @[ @"alBufferDataStatic", @"alcMacOSXMixerOutputRate", @"alcMacOSXGetMixerOutputRate",
                               @"alcMacOSXRenderingQuality", @"alcMacOSXGetRenderingQuality", @"alcMacOSXMixerMaxiumumBusses",
                               @"alcMacOSXGetMixerMaxiumumBusses", @"alcASASetSource", @"alcASAGetSource",
                               @"alSourceRenderingQuality", @"alSourceAddNotification", @"alcOutputCapturerPrepare",
                               @"alcGetString", @"devprobeNoSuchFunction" ]) {
            const char *s = n.UTF8String;
            [found addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(n),
                                                        DPJObject(@"al", DPJBool(alGetProcAddress(s) != NULL),
                                                                  @"alc", DPJBool(alcGetProcAddress(dev, s) != NULL),
                                                                  @"dlsym", DPJBool(DPSym(s) != NULL), nil)]];
        }
        ALdouble (*getRate)(void) = (ALdouble(*)(void))alcGetProcAddress(dev, "alcMacOSXGetMixerOutputRate");
        NSString *rate = getRate ? DPJDouble(getRate()) : @"null";
        alGetError();
        DPReport(c, "fw.openal.procAddresses", YES, nil,
                 DPJObject(@"found", [NSString stringWithFormat:@"{%@}", [found componentsJoinedByString:@","]],
                           @"mixerOutputRate", rate, nil));
    });
    FWTry(c, "fw.openal.sources.limit", ^{
        ALuint sources[257];
        int n = 0;
        ALenum e = AL_NO_ERROR;
        for (; n < 257; n++) {
            alGenSources(1, &sources[n]);
            if ((e = alGetError()) != AL_NO_ERROR) break;
        }
        if (n > 0) alDeleteSources(n, sources);
        const ALenum deleted = alGetError();
        DPReport(c, "fw.openal.sources.limit", n < 257, nil,
                 DPJObject(@"made", DPJInt(n), @"e", DPJHex32(e), @"deleteE", DPJHex32(deleted), nil));
    });

    // Buffers filled in each form.
    const struct {
        const char *name;
        ALenum format;
        ALsizei size, freq;
        BOOL nullData;
    } fills[] = {
        {"mono8.100.22050", AL_FORMAT_MONO8, 100, 22050, NO},
        {"mono16.100.22050", AL_FORMAT_MONO16, 100, 22050, NO},
        {"mono16.3bytes", AL_FORMAT_MONO16, 3, 22050, NO},
        {"stereo8.100", AL_FORMAT_STEREO8, 100, 22050, NO},
        {"stereo16.100", AL_FORMAT_STEREO16, 100, 22050, NO},
        {"stereo16.6bytes", AL_FORMAT_STEREO16, 6, 22050, NO},
        {"stereo16.2bytes", AL_FORMAT_STEREO16, 2, 22050, NO},
        {"monoFloat32.100", 0x10010, 100, 22050, NO},
        {"stereoFloat32.100", 0x10011, 100, 22050, NO},
        {"format0.100", 0, 100, 22050, NO},
        {"format0x1234.100", 0x1234, 100, 22050, NO},
        {"format-1.100", -1, 100, 22050, NO},
        {"mono16.0bytes", AL_FORMAT_MONO16, 0, 22050, NO},
        {"mono16.0bytes.nullData", AL_FORMAT_MONO16, 0, 22050, YES},
        {"mono16.freq0", AL_FORMAT_MONO16, 100, 0, NO},
        {"mono16.freq1", AL_FORMAT_MONO16, 100, 1, NO},
        {"mono16.freq8000", AL_FORMAT_MONO16, 100, 8000, NO},
        {"mono16.freq192000", AL_FORMAT_MONO16, 100, 192000, NO},
        {"mono16.freq384000", AL_FORMAT_MONO16, 100, 384000, NO},
        {"mono16.freq-1", AL_FORMAT_MONO16, 100, -1, NO},
    };
    for (size_t i = 0; i < sizeof fills / sizeof fills[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.openal.alBufferData.%s", fills[i].name];
        const ALenum format = fills[i].format;
        const ALsizei size = fills[i].size, freq = fills[i].freq;
        const BOOL nullData = fills[i].nullData;
        FWTry(c, name.UTF8String, ^{
            ALuint b = 0;
            alGenBuffers(1, &b);
            alGetError();
            alBufferData(b, format, nullData ? NULL : silence, size, freq);
            const ALenum e = alGetError();
            NSString *info = bufferInfo(b);
            alDeleteBuffers(1, &b);
            alGetError();
            DPReport(c, name.UTF8String, e == AL_NO_ERROR, nil, DPJObject(@"e", DPJHex32(e), @"buffer", info, nil));
        });
    }

    // The script's steps: a second of MONO16 at 22050 attached to a source,
    // then filled again with 4410 bytes, in format 0, and with no bytes.
    FWTry(c, "fw.openal.aldiff.bufferData", ^{
        ALuint b = 0, s = 0;
        alGenBuffers(1, &b);
        alBufferData(b, AL_FORMAT_MONO16, silence, 44100, 22050);
        alGenSources(1, &s);
        alSourcef(s, AL_GAIN, 0);
        alSourcei(s, AL_BUFFER, (ALint)b);
        alGetError();
        NSMutableArray *steps = [NSMutableArray array];
        const struct {
            const char *label;
            ALenum format;
            ALsizei size;
        } refills[] = {{"a buffer attached", AL_FORMAT_MONO16, 4410},
                       {"a buffer attached, filled in format 0", 0, 4410},
                       {"a buffer attached, filled with no bytes", AL_FORMAT_MONO16, 0}};
        for (int i = 0; i < 3; i++) {
            alBufferData(b, refills[i].format, silence, refills[i].size, 22050);
            const ALenum e = alGetError();
            const ALCenum ce = alcGetError(dev);
            [steps addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(refills[i].label),
                                                        DPJObject(@"e", DPJHex32(e), @"ce", DPJHex32(ce),
                                                                  @"buffer", bufferInfo(b), nil)]];
        }
        alSourcei(s, AL_BUFFER, 0);
        alDeleteSources(1, &s);
        alDeleteBuffers(1, &b);
        alGetError();
        DPReport(c, "fw.openal.aldiff.bufferData", YES, nil, [NSString stringWithFormat:@"{%@}", [steps componentsJoinedByString:@","]]);
    });

    // Refusals of buffers and sources, none of them playing.
    FWTry(c, "fw.openal.refusals", ^{
        ALuint mono = 0, stereo = 0, s = 0, none = 0;
        alGenBuffers(1, &mono);
        alBufferData(mono, AL_FORMAT_MONO16, silence, 400, 22050);
        alGenBuffers(1, &stereo);
        alBufferData(stereo, AL_FORMAT_STEREO16, silence, 400, 22050);
        alGenSources(1, &s);
        alSourcef(s, AL_GAIN, 0);
        alGetError();
        NSMutableArray *out = [NSMutableArray array];
        void (^note)(NSString *, NSString *) = ^(NSString *what, NSString *more) {
            const ALenum e = alGetError();
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(what),
                                                      more ? DPJObject(@"e", DPJHex32(e), @"value", more, nil)
                                                           : DPJObject(@"e", DPJHex32(e), nil)]];
        };
        ALint v = -1;
        alGetSourcei(s, AL_SOURCE_TYPE, &v);
        note(@"sourceType.initial", DPJHex32((uint32_t)v));
        alGetSourcei(s, AL_SOURCE_STATE, &v);
        note(@"sourceState.initial", DPJHex32((uint32_t)v));
        alSourcei(s, AL_BUFFER, 12345);
        note(@"AL_BUFFER.noSuchBuffer", nil);
        alSourcei(s, AL_BUFFER, (ALint)mono);
        alGetSourcei(s, AL_SOURCE_TYPE, &v);
        note(@"sourceType.afterAL_BUFFER", DPJHex32((uint32_t)v));
        alDeleteBuffers(1, &mono);
        note(@"alDeleteBuffers.attached", DPJBool(alIsBuffer(mono)));
        alSourcei(s, AL_BUFFER, 0);
        alGetSourcei(s, AL_SOURCE_TYPE, &v);
        note(@"sourceType.afterAL_BUFFER0", DPJHex32((uint32_t)v));
        const ALuint both[2] = {mono, stereo};
        alSourceQueueBuffers(s, 2, both);
        note(@"alSourceQueueBuffers.twoFormats", nil);
        alGetSourcei(s, AL_BUFFERS_QUEUED, &v);
        note(@"buffersQueued", DPJInt(v));
        ALuint back[2] = {0, 0};
        alSourceUnqueueBuffers(s, 1, back);
        note(@"alSourceUnqueueBuffers.noneProcessed", nil);
        alSourceStop(s);
        alSourcei(s, AL_BUFFER, 0);
        alGetError();
        alGenBuffers(-1, &none);
        note(@"alGenBuffers:-1", nil);
        alSourcef(s, AL_PITCH, 0);
        ALfloat f = -1;
        alGetSourcef(s, AL_PITCH, &f);
        note(@"AL_PITCH:0", DPJDouble(f));
        alSourcef(s, AL_GAIN, -1);
        note(@"AL_GAIN:-1", nil);
        alSourcei(s, AL_LOOPING, 2);
        note(@"AL_LOOPING:2", nil);
        alListenerf(AL_GAIN, -1);
        note(@"listener.AL_GAIN:-1", nil);
        alListenerf(AL_GAIN, 0);
        alDistanceModel(0x1234);
        note(@"alDistanceModel:0x1234", nil);
        alGetError();
        alBufferi(stereo, AL_FREQUENCY, 8000);
        note(@"alBufferi.AL_FREQUENCY", nil);
        alDeleteBuffers(1, &none);
        note(@"alDeleteBuffers.null", nil);
        alGetError();
        alGetError();
        note(@"alGetError.twice", nil);
        alSourcei(s, AL_BUFFER, 0);
        alDeleteSources(1, &s);
        alDeleteBuffers(1, &mono);
        alDeleteBuffers(1, &stereo);
        alGetError();
        DPReport(c, "fw.openal.refusals", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });

    // Contexts let go of: a second context made current and destroyed while
    // it is, then the device closed while the first still is, then both as
    // the API asks.
    if (DPStep(c, "fw.openal.alcDestroyContext.current")) {
        FWTry(c, "fw.openal.alcDestroyContext.current", ^{
            ALCcontext *second = alcCreateContext(dev, NULL);
            const ALCboolean made2 = second ? alcMakeContextCurrent(second) : ALC_FALSE;
            if (second) alcDestroyContext(second);
            const ALCenum ce = alcGetError(dev);
            ALCcontext *now = alcGetCurrentContext();
            DPReport(c, "fw.openal.alcDestroyContext.current", second != NULL, nil,
                     DPJObject(@"made", DPJBool(second != NULL), @"current", DPJInt(made2), @"ce", DPJHex32(ce),
                               @"currentAfter", DPJStr(now == NULL ? @"none" : now == second ? @"the destroyed one" : @"another"),
                               nil));
            alcMakeContextCurrent(ctx);
            alcGetError(dev);
        });
    }
    const ALCboolean none = alcMakeContextCurrent(NULL);
    BOOL closed = NO;
    if (DPStep(c, "fw.openal.alcCloseDevice.withContext")) {
        const ALCboolean r = alcCloseDevice(dev);
        const ALCenum ce = alcGetError(r ? NULL : dev);
        closed = r != ALC_FALSE;
        DPReport(c, "fw.openal.alcCloseDevice.withContext", YES, nil,
                 DPJObject(@"madeNoneCurrent", DPJInt(none), @"closed", DPJInt(r), @"ce", DPJHex32(ce), nil));
    }
    if (!closed) {
        alcDestroyContext(ctx);
        const ALCenum ce = alcGetError(dev);
        const ALCboolean r = alcCloseDevice(dev);
        DPReport(c, "fw.openal.alcCloseDevice", r != ALC_FALSE, nil,
                 DPJObject(@"destroyCe", DPJHex32(ce), @"closed", DPJInt(r), nil));
    }
}
