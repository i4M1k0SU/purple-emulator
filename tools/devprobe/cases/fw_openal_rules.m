// Where iOS's own OpenAL draws its lines (behaviour), asked of the device:
// Purple Emulator's engine (core/src/al_engine.mm, Rules) draws them where
// the iOS 27.2 simulator's framework did (tests/data/aldiff-ios-27.2.txt),
// and is to draw them where the device does.
//
// - fw_openal_names: how sources and buffers are named -- made one by one in
//   turn, in runs, four at a time -- whether a name of one is ever a name of
//   the other, whether a deleted name comes back, the first names in a new
//   context and on a device opened again, and a buffer's name given to the
//   source calls.
// - fw_openal_no_source: each source call of a name that is no source -- a
//   deleted source's, 0, a buffer's and 0xFEEDFAC -- with a context current.
// - fw_openal_listener_nan: a NaN and an infinity given to the listener's
//   position, velocity and orientation, and to a source's position, velocity
//   and direction, and what each reads back.
// - fw_openal_empty_fill: a buffer filled from no data with no bytes, from
//   data with no bytes and from no data with 100 bytes, as it was made,
//   filled, filled and taken off a source, filled by alBufferDataStatic and
//   taken off, and held by a source; and its AL_SIZE afterwards.
// - fw_openal_unqueue_past_queue: alSourceUnqueueBuffers of one buffer, three
//   times, after a queue of two has played out, and while a queue plays with
//   one buffer of it processed.
// - fw_openal_source_ranges: a source's properties set out of their range.
// - fw_openal_no_context and fw_openal_no_context_closed: the source calls,
//   alGenSources and alDeleteSources, the listener's, the global state's and
//   alBufferData with no context current -- none made current, the context
//   suspended too, and the context destroyed and its device closed -- and
//   what is left once the context is current again.
// - fw_openal_no_such_device: a device of a name there is none of. On iOS
//   9.0.2 it opened, and the process ended before the next line of the case
//   that asked it then (cases/fw_openal.m), in every run.
//
// The cases more likely to end the process are the later ones, and the
// closed device's and the device of no such name last of all. What leaves
// nothing the next line needs -- a line, or a state with no context and the
// line of what it left -- is a step of its own, so a call that ends the
// process loses that alone (README, "Going on after a death").
//
// Nothing is heard: the listener's gain is 0 as soon as a context is current,
// a source's gain is 0 before anything else is asked of it, and every buffer
// is silence; what plays, plays nothing at no gain. A case is not asked while
// another app plays, and lets the session go afterwards (fw_openal.h).
//
// Lines fw.openal.<subject>.<what>. "e" is alGetError right after the call. A
// slot a call writes through a pointer is 0xA5A5A5A5 before the call and a
// float is said by its bits, so "0xa5a5a5a5" is one the call did not write; a
// count or a size the call did not write is "untouched". A name is said as it
// is where names are the question, and else by which of the case's own it is:
// the names go on from what the cases before made, on the device and under
// Purple Emulator alike, and are not the same on the two.

#import <OpenAL/oalStaticBufferExtension.h>
#include <math.h>
#include <string.h>

#import "fw_openal.h"

// Silence: half a second of MONO16 at 44100 Hz, a second at 22050.
static uint8_t quiet[44100];
// What alBufferDataStatic is given: silence the framework reads for as long as
// a buffer has it, so never written and never freed.
static uint8_t quietStatic[4410];

static const ALuint kUnwritten = 0xA5A5A5A5u;

// The bits of a NaN, of the infinities, and of 1 and -1.
#define FWAL_NAN 0x7FC00000u
#define FWAL_INF 0x7F800000u
#define FWAL_NEG_INF 0xFF800000u
#define FWAL_ONE 0x3F800000u
#define FWAL_NEG_ONE 0xBF800000u

// ------------------------------------------------------------------ helpers

static NSString *jErr(ALenum e) { return DPJHex32((uint32_t)e); }
static NSString *jHex(ALint v) { return DPJHex32((uint32_t)v); }

// A count or a size, "untouched" where the call did not write it.
static NSString *jCount(ALint v) { return v == (ALint)kUnwritten ? @"\"untouched\"" : DPJInt(v); }

static NSString *jBits(ALfloat f) {
    uint32_t u;
    memcpy(&u, &f, sizeof u);
    return DPJHex32(u);
}

static NSString *jBitsList(const ALfloat *v, int n) {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < n; i++) [out addObject:jBits(v[i])];
    return DPJArray(out);
}

static ALfloat floatOfBits(uint32_t u) {
    ALfloat f;
    memcpy(&f, &u, sizeof f);
    return f;
}

static void unwrittenFloats(ALfloat *v, int n) {
    for (int i = 0; i < n; i++) v[i] = floatOfBits(kUnwritten);
}

static NSString *jNames(const ALuint *v, int n) {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < n; i++) [out addObject:DPJHex32(v[i])];
    return DPJArray(out);
}

static NSString *jErrs(const ALenum *e, int n) {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < n; i++) [out addObject:jErr(e[i])];
    return DPJArray(out);
}

// Each name less the one made before it.
static NSString *jSteps(const ALuint *v, int n) {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 1; i < n; i++) [out addObject:DPJInt((long long)v[i] - (long long)v[i - 1])];
    return DPJArray(out);
}

static BOOL among(ALuint v, const ALuint *list, int n) {
    for (int i = 0; i < n; i++)
        if (list[i] == v) return YES;
    return NO;
}

static NSString *jObjectOf(NSArray *pairs) {
    return [NSString stringWithFormat:@"{%@}", [pairs componentsJoinedByString:@","]];
}

static NSString *jPair(const char *key, NSString *value) {
    return [NSString stringWithFormat:@"%@:%@", DPJCStr(key), value];
}

static ALint sourceInt(ALuint s, ALenum p) {
    ALint v = (ALint)kUnwritten;
    alGetSourcei(s, p, &v);
    return v;
}

// A source, its gain 0 before anything else is asked of it.
static ALuint quietSource(void) {
    ALuint s = kUnwritten;
    alGenSources(1, &s);
    alSourcef(s, AL_GAIN, 0);
    return s;
}

// `bytes` of MONO16 silence at `freq`.
static ALuint quietBuffer(ALsizei bytes, ALsizei freq) {
    ALuint b = kUnwritten;
    alGenBuffers(1, &b);
    alBufferData(b, AL_FORMAT_MONO16, quiet, bytes, freq);
    return b;
}

// A source stopped, its buffers taken off and deleted; a buffer deleted. What
// they raise is nobody's answer.
static void dropSource(ALuint s) {
    alSourceStop(s);
    alSourcei(s, AL_BUFFER, 0);
    alDeleteSources(1, &s);
    alGetError();
}

static void dropBuffer(ALuint b) {
    alDeleteBuffers(1, &b);
    alGetError();
}

// The default device and a context of it, made current, its listener's gain 0.
typedef struct {
    ALCdevice *dev;
    ALCcontext *ctx;
} Rig;

static void rigDown(Rig *r) {
    if (r->ctx) {
        alcMakeContextCurrent(NULL);
        alcDestroyContext(r->ctx);
    }
    if (r->dev) alcCloseDevice(r->dev);
    r->ctx = NULL;
    r->dev = NULL;
    alGetError();
    FWALLetGo(NULL);
}

// NO, with `name` said to be skipped, where another app plays or there is no
// device or no context.
static BOOL rigUp(DPCase *c, const char *name, Rig *r) {
    r->dev = NULL;
    r->ctx = NULL;
    if (FWALSession().otherAudioPlaying) {
        DPSkip(c, name, "another app's audio is playing");
        return NO;
    }
    r->dev = alcOpenDevice(NULL);
    r->ctx = r->dev ? alcCreateContext(r->dev, NULL) : NULL;
    if (!r->ctx || !alcMakeContextCurrent(r->ctx)) {
        const BOOL opened = r->dev != NULL;
        rigDown(r);
        DPSkip(c, name, opened ? "no context was made current" : "the default device did not open");
        return NO;
    }
    alListenerf(AL_GAIN, 0);
    alGetError();
    return YES;
}

// The listener and the global state as OpenAL begins them.
static void listenerAsItBegins(void) {
    static const ALfloat orientation[6] = {0, 0, -1, 0, 1, 0};
    alListener3f(AL_POSITION, 0, 0, 0);
    alListener3f(AL_VELOCITY, 0, 0, 0);
    alListenerfv(AL_ORIENTATION, orientation);
    alDistanceModel(AL_INVERSE_DISTANCE_CLAMPED);
    alDopplerFactor(1);
    alSpeedOfSound(343.3f);
}

// A source call of `s`, `q` the buffer it queues or attaches, and what it left:
// {"e"}, and "value", what it returned or wrote, where it does either.
static NSString *askSource(const char *call, ALuint s, ALuint q, NSString *(^label)(ALuint)) {
    NSString *value = nil;
    if (!strcmp(call, "alSourceStop")) {
        alSourceStop(s);
    } else if (!strcmp(call, "alSourcePlay")) {
        alSourcePlay(s);
    } else if (!strcmp(call, "alSourcePause")) {
        alSourcePause(s);
    } else if (!strcmp(call, "alSourceRewind")) {
        alSourceRewind(s);
    } else if (!strcmp(call, "alSourcef")) {
        alSourcef(s, AL_PITCH, 0.75f);
    } else if (!strcmp(call, "alSource3f")) {
        alSource3f(s, AL_POSITION, 1, 2, 3);
    } else if (!strcmp(call, "alSourcefv")) {
        const ALfloat v[3] = {4, 5, 6};
        alSourcefv(s, AL_VELOCITY, v);
    } else if (!strcmp(call, "alSourcei")) {
        alSourcei(s, AL_SOURCE_RELATIVE, AL_TRUE);
    } else if (!strcmp(call, "alSourcei.AL_BUFFER")) {
        alSourcei(s, AL_BUFFER, (ALint)q);
    } else if (!strcmp(call, "alGetSourcei")) {
        ALint v = (ALint)kUnwritten;
        alGetSourcei(s, AL_SOURCE_STATE, &v);
        value = jHex(v);
    } else if (!strcmp(call, "alGetSourcef")) {
        ALfloat f = floatOfBits(kUnwritten);
        alGetSourcef(s, AL_PITCH, &f);
        value = jBits(f);
    } else if (!strcmp(call, "alGetSource3f")) {
        ALfloat f[3];
        unwrittenFloats(f, 3);
        alGetSource3f(s, AL_POSITION, &f[0], &f[1], &f[2]);
        value = jBitsList(f, 3);
    } else if (!strcmp(call, "alSourceQueueBuffers")) {
        alSourceQueueBuffers(s, 1, &q);
    } else if (!strcmp(call, "alSourceUnqueueBuffers")) {
        ALuint out = kUnwritten;
        alSourceUnqueueBuffers(s, 1, &out);
        value = label(out);
    } else if (!strcmp(call, "alIsSource")) {
        value = DPJInt(alIsSource(s));
    } else if (!strcmp(call, "alDeleteSources")) {
        alDeleteSources(1, &s);
    } else {
        return DPJStr(@"no such call in the case");
    }
    const ALenum e = alGetError();
    return value ? DPJObject(@"e", jErr(e), @"value", value, nil) : DPJObject(@"e", jErr(e), nil);
}

// ------------------------------------------------------------------ names

// A source and then a buffer made, said by their names and by how far each is
// from the highest name made before them, and let go of. Returns the highest
// name made now.
static ALuint firstNames(DPCase *c, const char *name, NSString *how, ALuint highest) {
    ALuint s = kUnwritten, b = kUnwritten;
    alGenSources(1, &s);
    const ALenum sE = alGetError();
    alSourcef(s, AL_GAIN, 0);
    alGetError();
    alGenBuffers(1, &b);
    const ALenum bE = alGetError();
    DPReport(c, name, sE == AL_NO_ERROR && bE == AL_NO_ERROR, nil,
             DPJObject(@"how", how, @"source", DPJHex32(s), @"sourceE", jErr(sE), @"buffer", DPJHex32(b),
                       @"bufferE", jErr(bE), @"sourceFromHighest", DPJInt((long long)s - (long long)highest),
                       @"bufferFromHighest", DPJInt((long long)b - (long long)highest), nil));
    dropSource(s);
    dropBuffer(b);
    if (s != kUnwritten) highest = MAX(highest, s);
    if (b != kUnwritten) highest = MAX(highest, b);
    return highest;
}

static ALuint highestOf(const ALuint *a, int na, const ALuint *b, int nb) {
    ALuint h = 0;
    for (int i = 0; i < na; i++) h = MAX(h, a[i]);
    for (int i = 0; i < nb; i++) h = MAX(h, b[i]);
    return h;
}

DP_CASE(fw_openal_names, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.names", &r)) return;
    // Every name made, of each kind, in the order made: 0 for one deleted.
    ALuint src[16], buf[16];
    int nsrc = 0, nbuf = 0;

    // One at a time, in turn: a source, a buffer, three times.
    ALuint alt[6];
    ALenum altE[6];
    for (int i = 0; i < 6; i++) {
        alt[i] = kUnwritten;
        if (i % 2 == 0) alGenSources(1, &alt[i]);
        else alGenBuffers(1, &alt[i]);
        altE[i] = alGetError();
        if (i % 2 == 0) {
            alSourcef(alt[i], AL_GAIN, 0);
            src[nsrc++] = alt[i];
        } else {
            buf[nbuf++] = alt[i];
        }
        alGetError();
    }
    DPReport(c, "fw.openal.names.alternating", YES, nil,
             DPJObject(@"names", jNames(alt, 6), @"e", jErrs(altE, 6), @"steps", jSteps(alt, 6), nil));

    // One at a time, in runs: three sources, then three buffers.
    ALuint run[6];
    ALenum runE[6];
    for (int i = 0; i < 6; i++) {
        run[i] = kUnwritten;
        if (i < 3) alGenSources(1, &run[i]);
        else alGenBuffers(1, &run[i]);
        runE[i] = alGetError();
        if (i < 3) {
            alSourcef(run[i], AL_GAIN, 0);
            src[nsrc++] = run[i];
        } else {
            buf[nbuf++] = run[i];
        }
        alGetError();
    }
    DPReport(c, "fw.openal.names.runs", YES, nil,
             DPJObject(@"names", jNames(run, 6), @"e", jErrs(runE, 6), @"steps", jSteps(run, 6), nil));

    // Four at a time: alGenSources(4), then alGenBuffers(4).
    ALuint four[8];
    for (int i = 0; i < 8; i++) four[i] = kUnwritten;
    alGenSources(4, four);
    const ALenum fourSE = alGetError();
    alGenBuffers(4, four + 4);
    const ALenum fourBE = alGetError();
    for (int i = 0; i < 4; i++) {
        alSourcef(four[i], AL_GAIN, 0);
        src[nsrc++] = four[i];
        buf[nbuf++] = four[4 + i];
    }
    alGetError();
    DPReport(c, "fw.openal.names.four", YES, nil,
             DPJObject(@"sources", jNames(four, 4), @"sourcesE", jErr(fourSE), @"buffers", jNames(four + 4, 4),
                       @"buffersE", jErr(fourBE), @"steps", jSteps(four, 8), nil));

    // The twenty together: how many sources have a buffer's name, how many
    // names there are, and where they lie.
    {
        int shared = 0, distinct = 0;
        ALuint all[32];
        int nall = 0;
        for (int i = 0; i < nsrc; i++) all[nall++] = src[i];
        for (int i = 0; i < nbuf; i++) all[nall++] = buf[i];
        for (int i = 0; i < nsrc; i++) shared += among(src[i], buf, nbuf);
        for (int i = 0; i < nall; i++) distinct += !among(all[i], all, i);
        ALuint lowest = all[0];
        for (int i = 1; i < nall; i++) lowest = MIN(lowest, all[i]);
        DPReport(c, "fw.openal.names.overall", YES, nil,
                 DPJObject(@"of", DPJInt(nall), @"distinct", DPJInt(distinct), @"sourcesWithABuffersName", DPJInt(shared),
                           @"lowest", DPJHex32(lowest), @"highest", DPJHex32(highestOf(src, nsrc, buf, nbuf)), nil));
    }

    // A buffer's name asked whether it is a source, and a source's whether
    // it is a buffer.
    {
        const ALboolean is = alIsSource(alt[1]);
        const ALenum e = alGetError();
        DPReport(c, "fw.openal.names.alIsSource:aBuffersName", YES, nil,
                 DPJObject(@"is", DPJInt(is), @"e", jErr(e), @"aSourceHasTheName", DPJBool(among(alt[1], src, nsrc)), nil));
    }
    {
        const ALboolean is = alIsBuffer(alt[0]);
        const ALenum e = alGetError();
        DPReport(c, "fw.openal.names.alIsBuffer:aSourcesName", YES, nil,
                 DPJObject(@"is", DPJInt(is), @"e", jErr(e), @"aBufferHasTheName", DPJBool(among(alt[0], buf, nbuf)), nil));
    }

    // A buffer's name given to alSourceStop and alDeleteSources, and what the
    // name is afterwards.
    {
        const ALuint name = run[3];
        const BOOL aSource = among(name, src, nsrc);
        alSourceStop(name);
        const ALenum stopE = alGetError();
        alDeleteSources(1, &name);
        const ALenum deleteE = alGetError();
        const ALboolean isBuffer = alIsBuffer(name);
        const ALboolean isSource = alIsSource(name);
        const ALenum isE = alGetError();
        DPReport(c, "fw.openal.names.aBuffersNameAsASource", YES, nil,
                 DPJObject(@"alSourceStop", DPJObject(@"e", jErr(stopE), nil),
                           @"alDeleteSources", DPJObject(@"e", jErr(deleteE), nil), @"isBufferAfter", DPJInt(isBuffer),
                           @"isSourceAfter", DPJInt(isSource), @"isE", jErr(isE), @"aSourceHadTheName", DPJBool(aSource),
                           nil));
    }

    // The first and the last source made deleted, and two made: whether a
    // deleted name comes back, and how far each is from the highest name made
    // before. Then the same of buffers.
    for (int kind = 0; kind < 2; kind++) {
        ALuint *list = kind ? buf : src;
        int *n = kind ? &nbuf : &nsrc;
        const ALuint gone[2] = {kind ? alt[1] : alt[0], kind ? four[7] : four[3]};
        const ALuint highest = highestOf(src, nsrc, buf, nbuf);
        if (kind) alDeleteBuffers(2, gone);
        else alDeleteSources(2, gone);
        const ALenum deleteE = alGetError();
        for (int i = 0; i < *n; i++)
            if (list[i] == gone[0] || list[i] == gone[1]) list[i] = 0;
        ALuint made[2] = {kUnwritten, kUnwritten};
        if (kind) alGenBuffers(2, made);
        else alGenSources(2, made);
        const ALenum genE = alGetError();
        for (int i = 0; i < 2; i++) {
            if (!kind) alSourcef(made[i], AL_GAIN, 0);
            list[(*n)++] = made[i];
        }
        alGetError();
        DPReport(c, kind ? "fw.openal.names.reuse.buffers" : "fw.openal.names.reuse.sources", YES, nil,
                 DPJObject(@"deleted", jNames(gone, 2), @"deleteE", jErr(deleteE), @"made", jNames(made, 2),
                           @"genE", jErr(genE),
                           @"reused", DPJArray(@[ DPJBool(among(made[0], gone, 2)), DPJBool(among(made[1], gone, 2)) ]),
                           @"fromHighest", DPJArray(@[ DPJInt((long long)made[0] - (long long)highest),
                                                       DPJInt((long long)made[1] - (long long)highest) ]),
                           nil));
    }

    // Everything let go of, and a new context made current: its first names.
    ALuint highest = highestOf(src, nsrc, buf, nbuf);
    for (int i = 0; i < nsrc; i++)
        if (src[i]) dropSource(src[i]);
    for (int i = 0; i < nbuf; i++)
        if (buf[i]) dropBuffer(buf[i]);
    alcMakeContextCurrent(NULL);
    alcDestroyContext(r.ctx);
    r.ctx = alcCreateContext(r.dev, NULL);
    const ALCboolean current = r.ctx ? alcMakeContextCurrent(r.ctx) : ALC_FALSE;
    alListenerf(AL_GAIN, 0);
    alGetError();
    highest = firstNames(c, "fw.openal.names.newContext", DPJObject(@"context", DPJInt(current), nil), highest);

    // The device closed and opened again: its first names.
    if (DPStep(c, "fw.openal.names.reopenedDevice")) {
        alcMakeContextCurrent(NULL);
        if (r.ctx) alcDestroyContext(r.ctx);
        const ALCboolean closed = alcCloseDevice(r.dev);
        r.ctx = NULL;
        r.dev = alcOpenDevice(NULL);
        r.ctx = r.dev ? alcCreateContext(r.dev, NULL) : NULL;
        const ALCboolean again = r.ctx ? alcMakeContextCurrent(r.ctx) : ALC_FALSE;
        alListenerf(AL_GAIN, 0);
        alGetError();
        firstNames(c, "fw.openal.names.reopenedDevice",
                   DPJObject(@"closed", DPJInt(closed), @"device", DPJBool(r.dev != NULL), @"context", DPJInt(again), nil),
                   highest);
    }
    rigDown(&r);
}

// ------------------------------------------------------------------ no source

// Every source call asked of a name that is no source, in this order.
static const char *const kSourceCalls[] = {
    "alSourceStop", "alSourcePlay", "alSourcePause", "alSourceRewind", "alSourcef", "alSource3f",
    "alSourcefv", "alSourcei", "alSourcei.AL_BUFFER", "alGetSourcei", "alGetSourcef", "alGetSource3f",
    "alSourceQueueBuffers", "alSourceUnqueueBuffers", "alIsSource", "alDeleteSources",
};

DP_CASE(fw_openal_no_source, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.noSource", &r)) return;
    ALuint deleted = quietSource();
    alDeleteSources(1, &deleted);
    const ALuint aBuffer = quietBuffer(4410, 22050);
    const ALuint queued = quietBuffer(4410, 22050);
    alGetError();
    NSString *(^label)(ALuint) = ^NSString *(ALuint b) {
        return b == queued ? DPJStr(@"the buffer queued") : DPJHex32(b);
    };
    const struct {
        const char *what;
        ALuint name;
    } asked[] = {{"deleted", deleted}, {"zero", 0}, {"aBuffersName", aBuffer}, {"0xFEEDFAC", 0xFEEDFAC}};
    for (size_t i = 0; i < sizeof asked / sizeof asked[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.openal.noSource.%s", asked[i].what];
        if (!DPStep(c, name.UTF8String)) continue;
        const ALuint s = asked[i].name;
        FWTry(c, name.UTF8String, ^{
            NSMutableArray *calls = [NSMutableArray array];
            for (size_t k = 0; k < sizeof kSourceCalls / sizeof kSourceCalls[0]; k++)
                [calls addObject:jPair(kSourceCalls[k], askSource(kSourceCalls[k], s, queued, label))];
            DPReport(c, name.UTF8String, YES, nil, jObjectOf(calls));
        });
    }
    dropBuffer(aBuffer);
    dropBuffer(queued);
    rigDown(&r);
}

// ------------------------------------------------------------------ NaN

typedef struct {
    const char *what;
    uint32_t v[6];
} Given;

// A vector: (x, y, z).
static const Given kVectors[] = {
    {"nanX", {FWAL_NAN, 0, 0}},
    {"nanAll", {FWAL_NAN, FWAL_NAN, FWAL_NAN}},
    {"inf", {FWAL_INF, 0, 0}},
    {"-inf", {FWAL_NEG_INF, 0, 0}},
};

// An orientation: "at" (0, 0, -1) and "up" (0, 1, 0), but for what is given.
static const Given kOrientations[] = {
    {"nanAt", {FWAL_NAN, 0, FWAL_NEG_ONE, 0, FWAL_ONE, 0}},
    {"nanUp", {0, 0, FWAL_NEG_ONE, 0, FWAL_NAN, 0}},
    {"nanAll", {FWAL_NAN, FWAL_NAN, FWAL_NAN, FWAL_NAN, FWAL_NAN, FWAL_NAN}},
    {"inf", {FWAL_INF, 0, FWAL_NEG_ONE, 0, FWAL_ONE, 0}},
    {"-inf", {FWAL_NEG_INF, 0, FWAL_NEG_ONE, 0, FWAL_ONE, 0}},
};

typedef enum { ByListener3f, ByListenerfv, BySource3f, BySourcefv } Setter;

static const struct {
    const char *name;
    Setter how;
    ALenum param;
} kNaNLines[] = {
    {"alListener3f.AL_POSITION", ByListener3f, AL_POSITION},
    {"alListener3f.AL_VELOCITY", ByListener3f, AL_VELOCITY},
    {"alListenerfv.AL_POSITION", ByListenerfv, AL_POSITION},
    {"alListenerfv.AL_VELOCITY", ByListenerfv, AL_VELOCITY},
    {"alListenerfv.AL_ORIENTATION", ByListenerfv, AL_ORIENTATION},
    {"alSource3f.AL_POSITION", BySource3f, AL_POSITION},
    {"alSource3f.AL_VELOCITY", BySource3f, AL_VELOCITY},
    {"alSource3f.AL_DIRECTION", BySource3f, AL_DIRECTION},
    {"alSourcefv.AL_POSITION", BySourcefv, AL_POSITION},
    {"alSourcefv.AL_VELOCITY", BySourcefv, AL_VELOCITY},
    {"alSourcefv.AL_DIRECTION", BySourcefv, AL_DIRECTION},
};

// Each of `given` set through `how` -- on the listener, or on source s --
// after a value that is taken, and read back the same way: {"e", "read" (the
// bits), "readE", "takenE" (what the value before raised)}.
static NSString *givenNaN(Setter how, ALenum param, ALuint s, const Given *given, size_t count) {
    const int width = param == AL_ORIENTATION ? 6 : 3;
    static const ALfloat taken[6] = {0, 0, -1, 0, 1, 0};
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < count; i++) {
        ALfloat v[6], back[6];
        for (int k = 0; k < 6; k++) v[k] = floatOfBits(given[i].v[k]);
        unwrittenFloats(back, 6);
        if (param == AL_ORIENTATION) alListenerfv(AL_ORIENTATION, taken);
        else if (how == ByListener3f || how == ByListenerfv) alListener3f(param, 1, 2, 3);
        else alSource3f(s, param, 1, 2, 3);
        const ALenum takenE = alGetError();
        switch (how) {
            case ByListener3f: alListener3f(param, v[0], v[1], v[2]); break;
            case ByListenerfv: alListenerfv(param, v); break;
            case BySource3f: alSource3f(s, param, v[0], v[1], v[2]); break;
            case BySourcefv: alSourcefv(s, param, v); break;
        }
        const ALenum e = alGetError();
        switch (how) {
            case ByListener3f: alGetListener3f(param, &back[0], &back[1], &back[2]); break;
            case ByListenerfv: alGetListenerfv(param, back); break;
            case BySource3f: alGetSource3f(s, param, &back[0], &back[1], &back[2]); break;
            case BySourcefv: alGetSourcefv(s, param, back); break;
        }
        const ALenum readE = alGetError();
        [out addObject:jPair(given[i].what, DPJObject(@"e", jErr(e), @"read", jBitsList(back, width),
                                                      @"readE", jErr(readE), @"takenE", jErr(takenE), nil))];
    }
    return jObjectOf(out);
}

DP_CASE(fw_openal_listener_nan, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.listenerNaN", &r)) return;
    const ALuint s = quietSource();
    alGetError();
    for (size_t i = 0; i < sizeof kNaNLines / sizeof kNaNLines[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.openal.listenerNaN.%s", kNaNLines[i].name];
        if (!DPStep(c, name.UTF8String)) continue;
        const Setter how = kNaNLines[i].how;
        const ALenum param = kNaNLines[i].param;
        FWTry(c, name.UTF8String, ^{
            NSString *v = param == AL_ORIENTATION
                              ? givenNaN(how, param, s, kOrientations, sizeof kOrientations / sizeof kOrientations[0])
                              : givenNaN(how, param, s, kVectors, sizeof kVectors / sizeof kVectors[0]);
            DPReport(c, name.UTF8String, YES, nil, v);
        });
        listenerAsItBegins();
        alGetError();
    }
    dropSource(s);
    rigDown(&r);
}

// ------------------------------------------------------------------ empty fills

static const struct {
    const char *name;
    const void *data;
    ALsizei size;
} kFills[] = {
    {"null.0", NULL, 0},
    {"data.0", quiet, 0},
    {"null.100", NULL, 100},
};

typedef enum { FillMade, FillFilled, FillDetached, FillStaticDetached, FillAttached, FillKinds } FillKind;
static const char *const kFillKinds[FillKinds] = {"made", "filled", "detached", "staticDetached", "attached"};

DP_CASE(fw_openal_empty_fill, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.emptyFill", &r)) return;
    alBufferDataStaticProcPtr fillStatic = (alBufferDataStaticProcPtr)alcGetProcAddress(NULL, "alBufferDataStatic");
    alGetError();
    alcGetError(NULL);
    for (int k = 0; k < FillKinds; k++) {
        for (size_t f = 0; f < sizeof kFills / sizeof kFills[0]; f++) {
            NSString *name = [NSString stringWithFormat:@"fw.openal.emptyFill.%s.%s", kFillKinds[k], kFills[f].name];
            if (!DPStep(c, name.UTF8String)) continue;
            if (k == FillStaticDetached && !fillStatic) {
                DPSkip(c, name.UTF8String, "alcGetProcAddress has no alBufferDataStatic");
                continue;
            }
            FWTry(c, name.UTF8String, ^{
                // The buffer as the line asks it: made; filled with 100 bytes
                // of MONO16 at 22050 Hz; that, attached to a source and taken
                // off with AL_BUFFER 0; filled by alBufferDataStatic, attached
                // and taken off; filled and attached.
                ALuint b = kUnwritten, s = 0;
                alGenBuffers(1, &b);
                if (k == FillStaticDetached) fillStatic((ALint)b, AL_FORMAT_MONO16, quietStatic, 100, 22050);
                else if (k != FillMade) alBufferData(b, AL_FORMAT_MONO16, quiet, 100, 22050);
                if (k == FillDetached || k == FillStaticDetached || k == FillAttached) {
                    s = quietSource();
                    alSourcei(s, AL_BUFFER, (ALint)b);
                    if (k != FillAttached) alSourcei(s, AL_BUFFER, 0);
                }
                const ALenum setupE = alGetError();
                ALint before = (ALint)kUnwritten;
                alGetBufferi(b, AL_SIZE, &before);
                alGetError();
                alBufferData(b, AL_FORMAT_MONO16, kFills[f].data, kFills[f].size, 22050);
                const ALenum e = alGetError();
                ALint size = (ALint)kUnwritten;
                alGetBufferi(b, AL_SIZE, &size);
                const ALenum sizeE = alGetError();
                if (s) dropSource(s);
                dropBuffer(b);
                DPReport(c, name.UTF8String, e == AL_NO_ERROR, nil,
                         DPJObject(@"setupE", jErr(setupE), @"sizeBefore", jCount(before), @"e", jErr(e),
                                   @"size", jCount(size), @"sizeE", jErr(sizeE), nil));
            });
        }
    }
    rigDown(&r);
}

// ------------------------------------------------------------------ unqueues

// What a source is: {"state", "queued", "processed", "readE"}.
static NSString *sourceNow(ALuint s) {
    const ALint state = sourceInt(s, AL_SOURCE_STATE);
    const ALint queued = sourceInt(s, AL_BUFFERS_QUEUED);
    const ALint processed = sourceInt(s, AL_BUFFERS_PROCESSED);
    const ALenum e = alGetError();
    return DPJObject(@"state", jHex(state), @"queued", jCount(queued), @"processed", jCount(processed),
                     @"readE", jErr(e), nil);
}

// alSourceUnqueueBuffers of one buffer, three times: what each raised and gave
// back, and the source after it.
static NSString *unqueueThrice(ALuint s, NSString *(^label)(ALuint)) {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        ALuint b = kUnwritten;
        alSourceUnqueueBuffers(s, 1, &b);
        const ALenum e = alGetError();
        NSString *after = sourceNow(s);
        [out addObject:DPJObject(@"e", jErr(e), @"out", label(b), @"after", after, nil)];
    }
    return DPJArray(out);
}

// until() every 5 ms, from `since`, until it holds or `limit` seconds have
// gone by; then then(whether it held, the milliseconds waited).
static void waitFor(DPCase *c, CFAbsoluteTime since, double limit, BOOL (^until)(void),
                    void (^then)(BOOL held, double ms)) {
    const BOOL held = until();
    const double waited = CFAbsoluteTimeGetCurrent() - since;
    if (held || waited >= limit) {
        then(held, waited * 1000.0);
        return;
    }
    DPAfter(c, 0.005, ^{ waitFor(c, since, limit, until, then); });
}

// The two queues asked, in order: two 10 ms buffers played out and stopped,
// and a 10 ms buffer and a 0.5 s one, asked once the first is processed and
// the second plays -- each MONO16 silence at 44100 Hz.
static const struct {
    const char *name, *waited;
    const char *labels[2];
    ALsizei bytes[2];
    BOOL whilePlaying;
    double limit;
} kUnqueues[] = {
    {"fw.openal.unqueuePastQueue.stopped", "fw.openal.unqueuePastQueue.stopped.waited", {"first", "second"}, {882, 882}, NO, 2.0},
    {"fw.openal.unqueuePastQueue.playing", "fw.openal.unqueuePastQueue.playing.waited", {"short", "long"}, {882, 44100}, YES, 1.0},
};

// The case's device and what it plays: the case goes on in later turns.
static struct {
    Rig rig;
    ALuint s, first, second;
} gUnqueue;

static void unqueueAsk(DPCase *c, size_t i) {
    if (i >= sizeof kUnqueues / sizeof kUnqueues[0]) {
        rigDown(&gUnqueue.rig);
        return;
    }
    if (!DPStep(c, kUnqueues[i].name)) {
        unqueueAsk(c, i + 1);
        return;
    }
    gUnqueue.s = quietSource();
    gUnqueue.first = quietBuffer(kUnqueues[i].bytes[0], 44100);
    gUnqueue.second = quietBuffer(kUnqueues[i].bytes[1], 44100);
    const ALuint both[2] = {gUnqueue.first, gUnqueue.second};
    alSourceQueueBuffers(gUnqueue.s, 2, both);
    alSourcePlay(gUnqueue.s);
    const ALenum setupE = alGetError();
    const BOOL whilePlaying = kUnqueues[i].whilePlaying;
    waitFor(c, CFAbsoluteTimeGetCurrent(), kUnqueues[i].limit,
            ^BOOL {
                const ALint state = sourceInt(gUnqueue.s, AL_SOURCE_STATE);
                const ALint processed = sourceInt(gUnqueue.s, AL_BUFFERS_PROCESSED);
                alGetError();
                return whilePlaying ? (processed >= 1 || state != AL_PLAYING) : state == AL_STOPPED;
            },
            ^(BOOL held, double ms) {
                NSString *before = sourceNow(gUnqueue.s);
                NSString *unqueued = unqueueThrice(gUnqueue.s, ^NSString *(ALuint b) {
                    return b == gUnqueue.first    ? DPJCStr(kUnqueues[i].labels[0])
                           : b == gUnqueue.second ? DPJCStr(kUnqueues[i].labels[1])
                                                  : DPJHex32(b);
                });
                DPReport(c, kUnqueues[i].name, YES, nil,
                         DPJObject(@"setupE", jErr(setupE), @"before", before, @"unqueue", unqueued, nil));
                // Apart, so that the line above is the same on every run.
                DPReport(c, kUnqueues[i].waited, held, nil,
                         DPJObject(@"held", DPJBool(held), @"ms", DPJInt(llround(ms)), nil));
                dropSource(gUnqueue.s);
                dropBuffer(gUnqueue.first);
                dropBuffer(gUnqueue.second);
                unqueueAsk(c, i + 1);
            });
}

DP_CASE(fw_openal_unqueue_past_queue, behaviour) {
    if (!rigUp(c, "fw.openal.unqueuePastQueue", &gUnqueue.rig)) return;
    unqueueAsk(c, 0);
}

// ------------------------------------------------------------------ ranges

static const struct {
    const char *name;
    ALenum param;
    ALfloat value;
} kRanges[] = {
    {"AL_GAIN:-0.01", AL_GAIN, -0.01f},
    {"AL_PITCH:-1", AL_PITCH, -1},
    {"AL_PITCH:0", AL_PITCH, 0},
    {"AL_ROLLOFF_FACTOR:-1", AL_ROLLOFF_FACTOR, -1},
    {"AL_MAX_DISTANCE:0", AL_MAX_DISTANCE, 0},
    {"AL_CONE_OUTER_GAIN:0", AL_CONE_OUTER_GAIN, 0},
    {"AL_CONE_OUTER_GAIN:1.5", AL_CONE_OUTER_GAIN, 1.5f},
    {"AL_REFERENCE_DISTANCE:0", AL_REFERENCE_DISTANCE, 0},
    {"AL_REFERENCE_DISTANCE:-1", AL_REFERENCE_DISTANCE, -1},
};

DP_CASE(fw_openal_source_ranges, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.sourceRanges", &r)) return;
    for (size_t i = 0; i < sizeof kRanges / sizeof kRanges[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.openal.sourceRanges.%s", kRanges[i].name];
        if (!DPStep(c, name.UTF8String)) continue;
        const ALenum param = kRanges[i].param;
        const ALfloat value = kRanges[i].value;
        FWTry(c, name.UTF8String, ^{
            // A source of its own, as it was made but for its gain of 0.
            const ALuint s = quietSource();
            alGetError();
            ALfloat before = floatOfBits(kUnwritten), read = floatOfBits(kUnwritten);
            alGetSourcef(s, param, &before);
            const ALenum beforeE = alGetError();
            alSourcef(s, param, value);
            const ALenum e = alGetError();
            alGetSourcef(s, param, &read);
            const ALenum readE = alGetError();
            dropSource(s);
            DPReport(c, name.UTF8String, e == AL_NO_ERROR, nil,
                     DPJObject(@"before", jBits(before), @"beforeE", jErr(beforeE), @"e", jErr(e), @"read", jBits(read),
                               @"readE", jErr(readE), nil));
        });
    }
    rigDown(&r);
}

// ------------------------------------------------------------------ no context

// What a case with no context current asks with: sources -- four with a 0.1 s
// buffer attached and looping, three of them playing where the case says;
// one with a buffer queued, whose properties are set; and one to delete --
// and buffers: the one looped, two to queue, and one to fill.
typedef struct {
    ALuint play, pause, stop, rewind, props, del;
    ALuint loop, q1, q2, data;
} NoContext;

static void noContextMake(NoContext *n, BOOL playing) {
    n->loop = quietBuffer(4410, 22050);
    n->q1 = quietBuffer(4410, 22050);
    n->q2 = quietBuffer(4410, 22050);
    n->data = quietBuffer(100, 22050);
    n->play = quietSource();
    n->pause = quietSource();
    n->stop = quietSource();
    n->rewind = quietSource();
    n->props = quietSource();
    n->del = quietSource();
    const ALuint looped[4] = {n->play, n->pause, n->stop, n->rewind};
    for (int i = 0; i < 4; i++) {
        alSourcei(looped[i], AL_BUFFER, (ALint)n->loop);
        alSourcei(looped[i], AL_LOOPING, AL_TRUE);
    }
    if (playing) {
        alSourcePlay(n->pause);
        alSourcePlay(n->stop);
        alSourcePlay(n->rewind);
    }
    alSourceQueueBuffers(n->props, 1, &n->q1);
    listenerAsItBegins();
}

// What alGenSources made with no context, if anything: let go of with the rest.
static ALuint gMadeWithNoContext = 0xA5A5A5A5u;

static void noContextLetGo(const NoContext *n) {
    const ALuint sources[6] = {n->play, n->pause, n->stop, n->rewind, n->props, n->del};
    for (int i = 0; i < 6; i++) dropSource(sources[i]);
    if (gMadeWithNoContext != kUnwritten && gMadeWithNoContext && alIsSource(gMadeWithNoContext))
        dropSource(gMadeWithNoContext);
    const ALuint buffers[4] = {n->loop, n->q1, n->q2, n->data};
    for (int i = 0; i < 4; i++) dropBuffer(buffers[i]);
    listenerAsItBegins();
    alGetError();
}

// Every call asked with no context current, in this order: alGetError first,
// before any other call.
static const char *const kNoContextCalls[] = {
    "alGetError", "alSourceStop", "alSourcePlay", "alSourcePause", "alSourceRewind", "alSourcef",
    "alSource3f", "alSourcefv", "alSourcei", "alGetSourcei", "alSourceQueueBuffers",
    "alSourceUnqueueBuffers", "alIsSource", "alGenSources", "alDeleteSources", "alListenerf",
    "alListener3f", "alListenerfv", "alGetListenerf", "alDistanceModel", "alDopplerFactor",
    "alSpeedOfSound", "alBufferData",
};

// One of kNoContextCalls: stop, play, pause and rewind of the source that
// shows it (stopped, initial, playing and playing), the rest of the source
// calls of the one with a buffer queued, and what each left, as askSource.
static NSString *askWithNoContext(const char *call, const NoContext *n) {
    NSString *(^label)(ALuint) = ^NSString *(ALuint b) {
        return b == n->q1 ? DPJStr(@"q1") : b == n->q2 ? DPJStr(@"q2") : DPJHex32(b);
    };
    if (!strcmp(call, "alGetError")) return DPJObject(@"e", jErr(alGetError()), nil);
    if (!strcmp(call, "alSourceStop")) return askSource(call, n->stop, n->q2, label);
    if (!strcmp(call, "alSourcePlay")) return askSource(call, n->play, n->q2, label);
    if (!strcmp(call, "alSourcePause")) return askSource(call, n->pause, n->q2, label);
    if (!strcmp(call, "alSourceRewind")) return askSource(call, n->rewind, n->q2, label);
    if (!strncmp(call, "alSource", 8) || !strncmp(call, "alGetSource", 11) || !strcmp(call, "alIsSource"))
        return askSource(call, n->props, n->q2, label);
    NSString *value = nil;
    if (!strcmp(call, "alGenSources")) {
        ALuint s = kUnwritten;
        alGenSources(1, &s);
        gMadeWithNoContext = s;
        value = s == kUnwritten || s == 0 ? DPJHex32(s) : DPJStr(@"a name");
    } else if (!strcmp(call, "alDeleteSources")) {
        const ALuint s = n->del;
        alDeleteSources(1, &s);
    } else if (!strcmp(call, "alListenerf")) {
        alListenerf(AL_GAIN, 0);
    } else if (!strcmp(call, "alListener3f")) {
        alListener3f(AL_POSITION, 1, 2, 3);
    } else if (!strcmp(call, "alListenerfv")) {
        const ALfloat o[6] = {0, 0, 1, 0, 1, 0};
        alListenerfv(AL_ORIENTATION, o);
    } else if (!strcmp(call, "alGetListenerf")) {
        ALfloat g = floatOfBits(kUnwritten);
        alGetListenerf(AL_GAIN, &g);
        value = jBits(g);
    } else if (!strcmp(call, "alDistanceModel")) {
        alDistanceModel(AL_LINEAR_DISTANCE);
    } else if (!strcmp(call, "alDopplerFactor")) {
        alDopplerFactor(0.5f);
    } else if (!strcmp(call, "alSpeedOfSound")) {
        alSpeedOfSound(400);
    } else if (!strcmp(call, "alBufferData")) {
        alBufferData(n->data, AL_FORMAT_MONO16, quiet, 200, 22050);
    } else {
        return DPJStr(@"no such call in the case");
    }
    const ALenum e = alGetError();
    return value ? DPJObject(@"e", jErr(e), @"value", value, nil) : DPJObject(@"e", jErr(e), nil);
}

static NSString *loopedNow(ALuint s) {
    const ALboolean is = alIsSource(s);
    const ALint state = sourceInt(s, AL_SOURCE_STATE);
    return DPJObject(@"is", DPJInt(is), @"state", jHex(state), nil);
}

// Everything a call with no context would have changed, asked with the
// context current again: whether each source is one and its state, the
// properties set, whether the source deleted and the one made are sources,
// the listener, the global state and the size of the buffer filled.
static NSString *noContextNow(const NoContext *n) {
    NSString *play = loopedNow(n->play), *pause = loopedNow(n->pause);
    NSString *stop = loopedNow(n->stop), *rewind = loopedNow(n->rewind);
    ALfloat pitch = floatOfBits(kUnwritten), position[3], velocity[3];
    unwrittenFloats(position, 3);
    unwrittenFloats(velocity, 3);
    const ALboolean propsIs = alIsSource(n->props);
    const ALint propsState = sourceInt(n->props, AL_SOURCE_STATE);
    alGetSourcef(n->props, AL_PITCH, &pitch);
    alGetSource3f(n->props, AL_POSITION, &position[0], &position[1], &position[2]);
    alGetSource3f(n->props, AL_VELOCITY, &velocity[0], &velocity[1], &velocity[2]);
    const ALint relative = sourceInt(n->props, AL_SOURCE_RELATIVE);
    const ALint queued = sourceInt(n->props, AL_BUFFERS_QUEUED);
    const ALint processed = sourceInt(n->props, AL_BUFFERS_PROCESSED);
    const ALboolean delIs = alIsSource(n->del);
    const BOOL made = gMadeWithNoContext != kUnwritten && gMadeWithNoContext != 0;
    const ALboolean madeIs = made ? alIsSource(gMadeWithNoContext) : AL_FALSE;
    ALfloat gain = floatOfBits(kUnwritten), lpos[3], orientation[6];
    unwrittenFloats(lpos, 3);
    unwrittenFloats(orientation, 6);
    alGetListenerf(AL_GAIN, &gain);
    alGetListener3f(AL_POSITION, &lpos[0], &lpos[1], &lpos[2]);
    alGetListenerfv(AL_ORIENTATION, orientation);
    const ALint model = alGetInteger(AL_DISTANCE_MODEL);
    const ALfloat doppler = alGetFloat(AL_DOPPLER_FACTOR);
    const ALfloat speed = alGetFloat(AL_SPEED_OF_SOUND);
    ALint size = (ALint)kUnwritten;
    alGetBufferi(n->data, AL_SIZE, &size);
    const ALenum readsE = alGetError();
    return DPJObject(
        @"play", play, @"pause", pause, @"stop", stop, @"rewind", rewind,
        @"props", DPJObject(@"is", DPJInt(propsIs), @"state", jHex(propsState), @"pitch", jBits(pitch),
                            @"position", jBitsList(position, 3), @"velocity", jBitsList(velocity, 3),
                            @"relative", jHex(relative), @"queued", jCount(queued), @"processed", jCount(processed), nil),
        @"del", DPJObject(@"is", DPJInt(delIs), nil),
        @"made", made ? DPJObject(@"is", DPJInt(madeIs), nil) : @"null",
        @"listener", DPJObject(@"gain", jBits(gain), @"position", jBitsList(lpos, 3),
                               @"orientation", jBitsList(orientation, 6), nil),
        @"distanceModel", jHex(model), @"dopplerFactor", jBits(doppler), @"speedOfSound", jBits(speed),
        @"dataSize", jCount(size), @"readsE", jErr(readsE), nil);
}

// One state with no context current: NULL made current, and the context
// suspended too where `suspend` says. Its line, the calls'; then the context
// current again (and processed, where it was suspended), and a line of what
// is left.
static void noContextState(DPCase *c, Rig *r, const char *state, BOOL suspend) {
    char name[96], after[112];
    snprintf(name, sizeof name, "fw.openal.noContext.%s", state);
    snprintf(after, sizeof after, "%s.after", name);
    if (!DPStep(c, name)) return;
    NoContext n;
    noContextMake(&n, YES);
    const ALenum setupE = alGetError();
    const ALint pauseBefore = sourceInt(n.pause, AL_SOURCE_STATE);
    const ALint stopBefore = sourceInt(n.stop, AL_SOURCE_STATE);
    const ALint rewindBefore = sourceInt(n.rewind, AL_SOURCE_STATE);
    alGetError();
    gMadeWithNoContext = kUnwritten;

    const ALCboolean none = alcMakeContextCurrent(NULL);
    const ALCenum noneCe = alcGetError(r->dev);
    ALCenum suspendCe = ALC_NO_ERROR;
    if (suspend) {
        alcSuspendContext(r->ctx);
        suspendCe = alcGetError(r->dev);
    }
    NSMutableArray *calls = [NSMutableArray array];
    for (size_t i = 0; i < sizeof kNoContextCalls / sizeof kNoContextCalls[0]; i++)
        [calls addObject:jPair(kNoContextCalls[i], askWithNoContext(kNoContextCalls[i], &n))];
    NSString *to = suspend ? DPJObject(@"alcMakeContextCurrent", DPJInt(none), @"ce", DPJHex32((uint32_t)noneCe),
                                       @"alcSuspendContext.ce", DPJHex32((uint32_t)suspendCe), nil)
                           : DPJObject(@"alcMakeContextCurrent", DPJInt(none), @"ce", DPJHex32((uint32_t)noneCe), nil);
    DPReport(c, name, none != ALC_FALSE, nil,
             DPJObject(@"setupE", jErr(setupE),
                       @"before", DPJObject(@"pause", jHex(pauseBefore), @"stop", jHex(stopBefore),
                                           @"rewind", jHex(rewindBefore), nil),
                       @"to", to, @"calls", jObjectOf(calls), nil));

    const ALCboolean back = alcMakeContextCurrent(r->ctx);
    const ALCenum backCe = alcGetError(r->dev);
    ALCenum processCe = ALC_NO_ERROR;
    if (suspend) {
        alcProcessContext(r->ctx);
        processCe = alcGetError(r->dev);
    }
    // Before any other call: an error the calls left for the context.
    const ALenum left = alGetError();
    NSString *now = noContextNow(&n);
    NSString *backJSON = suspend ? DPJObject(@"alcMakeContextCurrent", DPJInt(back), @"ce", DPJHex32((uint32_t)backCe),
                                             @"alcProcessContext.ce", DPJHex32((uint32_t)processCe), nil)
                                 : DPJObject(@"alcMakeContextCurrent", DPJInt(back), @"ce", DPJHex32((uint32_t)backCe), nil);
    DPReport(c, after, back != ALC_FALSE, nil, DPJObject(@"back", backJSON, @"left", jErr(left), @"now", now, nil));
    noContextLetGo(&n);
}

DP_CASE(fw_openal_no_context, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.noContext", &r)) return;
    noContextState(c, &r, "currentNull", NO);
    noContextState(c, &r, "suspended", YES);
    rigDown(&r);
}

// The names of a destroyed context and a closed device, asked again with a
// device and a context made again: whether each source and buffer is one,
// the size of the buffer filled with no device, and the first source's name.
static void closedReopened(DPCase *c, const NoContext *n) {
    ALCdevice *d = alcOpenDevice(NULL);
    const ALCenum openCe = alcGetError(NULL);
    ALCcontext *x = d ? alcCreateContext(d, NULL) : NULL;
    const ALCboolean current = x ? alcMakeContextCurrent(x) : ALC_FALSE;
    if (current) alListenerf(AL_GAIN, 0);
    alGetError();
    const ALuint sources[6] = {n->play, n->pause, n->stop, n->rewind, n->props, n->del};
    const ALuint buffers[4] = {n->loop, n->q1, n->q2, n->data};
    NSMutableArray *sourcesAre = [NSMutableArray array], *buffersAre = [NSMutableArray array];
    for (int i = 0; i < 6; i++) [sourcesAre addObject:DPJInt(alIsSource(sources[i]))];
    for (int i = 0; i < 4; i++) [buffersAre addObject:DPJInt(alIsBuffer(buffers[i]))];
    const ALenum isE = alGetError();
    ALint size = (ALint)kUnwritten;
    alGetBufferi(n->data, AL_SIZE, &size);
    const ALenum sizeE = alGetError();
    DPReport(c, "fw.openal.noContext.closed.reopened", current != ALC_FALSE, nil,
             DPJObject(@"device", DPJBool(d != NULL), @"ce", DPJHex32((uint32_t)openCe), @"context", DPJInt(current),
                       @"sources", DPJArray(sourcesAre), @"buffers", DPJArray(buffersAre), @"isE", jErr(isE),
                       @"dataSize", jCount(size), @"dataSizeE", jErr(sizeE), nil));
    for (int i = 0; i < 4; i++)
        if (alIsBuffer(buffers[i])) dropBuffer(buffers[i]);
    if (x) {
        alcMakeContextCurrent(NULL);
        alcDestroyContext(x);
    }
    if (d) alcCloseDevice(d);
    alGetError();
}

// The context destroyed and its device closed, the names kept: each call a
// step of its own, since a system that does not check for a context may end
// the process here.
DP_CASE(fw_openal_no_context_closed, behaviour) {
    Rig r;
    if (!rigUp(c, "fw.openal.noContext.closed", &r)) return;
    NoContext n;
    noContextMake(&n, NO);
    const ALenum setupE = alGetError();
    gMadeWithNoContext = kUnwritten;
    const ALCboolean none = alcMakeContextCurrent(NULL);
    alcDestroyContext(r.ctx);
    r.ctx = NULL;
    const ALCenum destroyCe = alcGetError(r.dev);
    const ALCboolean closed = alcCloseDevice(r.dev);
    const ALCenum closeCe = alcGetError(closed ? NULL : r.dev);
    if (closed) r.dev = NULL;
    DPReport(c, "fw.openal.noContext.closed.to", closed != ALC_FALSE, nil,
             DPJObject(@"setupE", jErr(setupE), @"alcMakeContextCurrent", DPJInt(none),
                       @"destroyCe", DPJHex32((uint32_t)destroyCe), @"closed", DPJInt(closed),
                       @"closeCe", DPJHex32((uint32_t)closeCe), nil));
    for (size_t i = 0; i < sizeof kNoContextCalls / sizeof kNoContextCalls[0]; i++) {
        NSString *name = [NSString stringWithFormat:@"fw.openal.noContext.closed.%s", kNoContextCalls[i]];
        if (!DPStep(c, name.UTF8String)) continue;
        DPReport(c, name.UTF8String, YES, nil, askWithNoContext(kNoContextCalls[i], &n));
    }
    if (DPStep(c, "fw.openal.noContext.closed.reopened")) closedReopened(c, &n);
    rigDown(&r);
}

// ------------------------------------------------------------------ no such device

// Last of OpenAL's cases. The line fw.openal.alcOpenDevice:noSuchName is as
// cases/fw_openal.m said it; the close of that device, and a device opened
// after it, are steps of their own, to say which of them the process ends in.
DP_CASE(fw_openal_no_such_device, behaviour) {
    if (FWALSession().otherAudioPlaying) {
        DPSkip(c, "fw.openal.alcOpenDevice:noSuchName", "another app's audio is playing");
        return;
    }
    ALCdevice *named = NULL;
    BOOL closed = NO;
    if (DPStep(c, "fw.openal.alcOpenDevice:noSuchName")) {
        named = alcOpenDevice("devprobe: no such device");
        const ALCenum ce = alcGetError(NULL);
        DPReport(c, "fw.openal.alcOpenDevice:noSuchName", named == NULL, nil,
                 DPJObject(@"device", DPJBool(named != NULL), @"ce", DPJHex32(ce), nil));
    }
    if (DPStep(c, "fw.openal.alcCloseDevice:noSuchName")) {
        const ALCboolean r = named ? alcCloseDevice(named) : ALC_FALSE;
        const ALCenum ce = alcGetError(NULL);
        closed = r != ALC_FALSE;
        DPReport(c, "fw.openal.alcCloseDevice:noSuchName", closed, nil,
                 DPJObject(@"opened", DPJBool(named != NULL), @"closed", DPJInt(r), @"ce", DPJHex32(ce), nil));
    }
    if (DPStep(c, "fw.openal.alcOpenDevice:NULL.afterNoSuchName")) {
        ALCdevice *d = alcOpenDevice(NULL);
        const ALCenum ce = alcGetError(NULL);
        const ALCboolean r = d ? alcCloseDevice(d) : ALC_FALSE;
        DPReport(c, "fw.openal.alcOpenDevice:NULL.afterNoSuchName", d != NULL, nil,
                 DPJObject(@"noSuchNameOpen", DPJBool(named != NULL && !closed), @"device", DPJBool(d != NULL),
                           @"ce", DPJHex32(ce), @"closed", DPJInt(r), nil));
    }
    FWALLetGo(NULL);
}
