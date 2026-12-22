// Which audio formats and files the system takes (behaviour): the status an
// output queue, a converter, an extended audio file's client format and a
// RemoteIO unit's stream format answer to each of a set of descriptions --
// linear PCM of every width and layout, ones whose sizes disagree with
// their flags, and the compressed formats -- and what the file readers make
// of files of each kind made here, with the right type hint, none and a
// wrong one. A refusal is a game without sound (no queue, a buffer of NULL),
// and Purple Emulator changes a description before the host sees it, on the
// grounds that the system of the era took it; these are the device's own
// answers.
//
// Nothing is started or played: a queue is made, asked what it holds, given
// a buffer and disposed of; the files are bytes in memory, or in the app's
// temporary directory for the readers that take a URL, removed at once.
// Lines fw.audiofiles.<what>.

#import <AVFAudio/AVAudioPlayer.h>

#import "fw_aac.h"
#import "fw_audio.h"

// ------------------------------------------------------------------ descriptions

enum {
    S = kAudioFormatFlagIsSignedInteger,
    P = kAudioFormatFlagIsPacked,
    F = kAudioFormatFlagIsFloat,
    BE = kAudioFormatFlagIsBigEndian,
    NI = kAudioFormatFlagIsNonInterleaved,
    AH = kAudioFormatFlagIsAlignedHigh,
};

typedef struct {
    const char *name;
    AudioStreamBasicDescription d;
} DPDescription;

#define LPCM(n, rate, flags, bpp, fpp, bpf, ch, bits) {n, {rate, kAudioFormatLinearPCM, flags, bpp, fpp, bpf, ch, bits, 0}}
#define CODED(n, rate, id, flags, bpp, fpp, bpf, ch, bits) {n, {rate, id, flags, bpp, fpp, bpf, ch, bits, 0}}

static const DPDescription descriptions[] = {
    LPCM("lpcm.s16.44100.2", 44100, S | P, 4, 1, 4, 2, 16),
    LPCM("lpcm.s16.22050.1", 22050, S | P, 2, 1, 2, 1, 16),
    LPCM("lpcm.u8.22050.1", 22050, P, 1, 1, 1, 1, 8),
    LPCM("lpcm.s8.22050.1", 22050, S | P, 1, 1, 1, 1, 8),
    LPCM("lpcm.s24packed.44100.2", 44100, S | P, 6, 1, 6, 2, 24),
    LPCM("lpcm.s24in32.alignedHigh.44100.2", 44100, S | AH, 8, 1, 8, 2, 24),
    LPCM("lpcm.s24in32.alignedLow.44100.2", 44100, S, 8, 1, 8, 2, 24),
    LPCM("lpcm.s32.44100.2", 44100, S | P, 8, 1, 8, 2, 32),
    LPCM("lpcm.f32.44100.2", 44100, F | P, 8, 1, 8, 2, 32),
    LPCM("lpcm.f64.44100.1", 44100, F | P, 8, 1, 8, 1, 64),
    LPCM("lpcm.8.24.44100.2.nonInterleaved", 44100, S | P | NI | (24 << kLinearPCMFormatFlagsSampleFractionShift), 4, 1, 4, 2, 32),
    LPCM("lpcm.s16be.44100.2", 44100, S | P | BE, 4, 1, 4, 2, 16),
    LPCM("lpcm.s16.44100.2.nonInterleaved", 44100, S | P | NI, 2, 1, 2, 2, 16),
    LPCM("lpcm.s16.44100.2.packedFrame8", 44100, S | P, 8, 1, 8, 2, 16),
    LPCM("lpcm.s16.44100.2.packet8frame4", 44100, S | P, 8, 1, 4, 2, 16),
    LPCM("lpcm.s16.44100.2.framesPerPacket1024", 44100, S | P, 4096, 1024, 4, 2, 16),
    LPCM("lpcm.s16.44100.6", 44100, S | P, 12, 1, 12, 6, 16),
    LPCM("lpcm.s16.8000.1", 8000, S | P, 2, 1, 2, 1, 16),
    LPCM("lpcm.s16.11025.1", 11025, S | P, 2, 1, 2, 1, 16),
    LPCM("lpcm.s16.32000.2", 32000, S | P, 4, 1, 4, 2, 16),
    LPCM("lpcm.s16.48000.2", 48000, S | P, 4, 1, 4, 2, 16),
    LPCM("lpcm.s16.96000.2", 96000, S | P, 4, 1, 4, 2, 16),
    LPCM("lpcm.s16.22222.1", 22222, S | P, 2, 1, 2, 1, 16),
    LPCM("lpcm.s16.rate0.1", 0, S | P, 2, 1, 2, 1, 16),
    LPCM("lpcm.s16.44100.channels0", 44100, S | P, 0, 1, 0, 0, 16),
    LPCM("lpcm.bits0.44100.2", 44100, S | P, 4, 1, 4, 2, 0),
    LPCM("lpcm.s16.44100.2.unpackedFrame0", 44100, S, 0, 1, 0, 2, 16),
    LPCM("lpcm.flags0.44100.2", 44100, 0, 4, 1, 4, 2, 16),
    CODED("format0", 44100, 0, 0, 4, 1, 4, 2, 16),
    CODED("ima4.44100.1", 44100, kAudioFormatAppleIMA4, 0, 34, 64, 0, 1, 0),
    CODED("ima4.44100.2", 44100, kAudioFormatAppleIMA4, 0, 68, 64, 0, 2, 0),
    CODED("aac.44100.2", 44100, kAudioFormatMPEG4AAC, 0, 0, 1024, 0, 2, 0),
    CODED("aac.22050.1", 22050, kAudioFormatMPEG4AAC, 0, 0, 1024, 0, 1, 0),
    CODED("mp3.44100.2", 44100, kAudioFormatMPEGLayer3, 0, 0, 1152, 0, 2, 0),
    CODED("alac.44100.2", 44100, kAudioFormatAppleLossless, 1, 0, 4096, 0, 2, 0),
    CODED("ulaw.8000.1", 8000, kAudioFormatULaw, 0, 1, 1, 1, 1, 8),
    CODED("alaw.8000.1", 8000, kAudioFormatALaw, 0, 1, 1, 1, 1, 8),
    CODED("amr.8000.1", 8000, kAudioFormatAMR, 0, 0, 160, 0, 1, 0),
    CODED("zzzz.44100.2", 44100, 'zzzz', 0, 4, 1, 4, 2, 16),
};

static const AudioStreamBasicDescription standard = {44100, kAudioFormatLinearPCM, S | P, 4, 1, 4, 2, 16, 0};

static void queueOutput(void *user, AudioQueueRef q, AudioQueueBufferRef b) {}

static NSString *queueAnswer(const AudioStreamBasicDescription *d) {
    AudioQueueRef q = NULL;
    const OSStatus st = AudioQueueNewOutput(d, queueOutput, NULL, NULL, NULL, 0, &q);
    if (!q) return DPJObject(@"status", FWJStatus(st), @"queue", DPJBool(NO), nil);
    AudioStreamBasicDescription held;
    memset(&held, 0, sizeof held);
    UInt32 size = sizeof held;
    const OSStatus heldStatus = AudioQueueGetProperty(q, kAudioQueueProperty_StreamDescription, &held, &size);
    AudioQueueBufferRef b = NULL;
    const OSStatus alloc = AudioQueueAllocateBuffer(q, 4096, &b);
    UInt32 channels = 0;
    size = sizeof channels;
    const OSStatus chStatus = AudioQueueGetProperty(q, kAudioQueueDeviceProperty_NumberChannels, &channels, &size);
    AudioQueueDispose(q, true);
    return DPJObject(@"status", FWJStatus(st), @"queue", DPJBool(YES), @"heldStatus", FWJStatus(heldStatus),
                     @"held", heldStatus == noErr ? FWJASBD(&held) : @"null", @"allocate", FWJStatus(alloc),
                     @"buffer", DPJBool(b != NULL), @"deviceChannels",
                     chStatus == noErr ? DPJUInt(channels) : FWJStatus(chStatus), nil);
}

static NSString *converterAnswer(const AudioStreamBasicDescription *from, const AudioStreamBasicDescription *to) {
    AudioConverterRef conv = NULL;
    const OSStatus st = AudioConverterNew(from, to, &conv);
    if (conv) AudioConverterDispose(conv);
    return FWJStatus(st);
}

// A WAV of `bytes` silent bytes in the format given.
static NSData *wav(uint16_t tag, uint16_t channels, uint32_t rate, uint16_t bits, uint16_t align, uint32_t byteRate,
                   NSData *fmtExtra, BOOL fact, uint32_t frames, uint32_t dataSaid, uint32_t dataPresent) {
    NSMutableData *d = [NSMutableData data];
    const uint32_t fmtSize = 16 + (uint32_t)fmtExtra.length;
    uint32_t riff = 4 + 8 + fmtSize + (fact ? 12 : 0) + 8 + dataSaid;
    [d appendBytes:"RIFF" length:4];
    [d appendBytes:&riff length:4];
    [d appendBytes:"WAVEfmt " length:8];
    [d appendBytes:&fmtSize length:4];
    [d appendBytes:&tag length:2];
    [d appendBytes:&channels length:2];
    [d appendBytes:&rate length:4];
    [d appendBytes:&byteRate length:4];
    [d appendBytes:&align length:2];
    [d appendBytes:&bits length:2];
    if (fmtExtra) [d appendData:fmtExtra];
    if (fact) {
        const uint32_t four = 4;
        [d appendBytes:"fact" length:4];
        [d appendBytes:&four length:4];
        [d appendBytes:&frames length:4];
    }
    [d appendBytes:"data" length:4];
    [d appendBytes:&dataSaid length:4];
    [d increaseLengthBy:dataPresent];
    return d;
}

static NSData *pcmWav(uint16_t tag, uint16_t channels, uint32_t rate, uint16_t bits) {
    const uint16_t align = (uint16_t)(channels * bits / 8);
    const uint32_t frames = rate / 10;
    return wav(tag, channels, rate, bits, align, rate * align, nil, NO, frames, frames * align, frames * align);
}

static void putBE16(NSMutableData *d, uint16_t v) {
    const uint8_t b[2] = {(uint8_t)(v >> 8), (uint8_t)v};
    [d appendBytes:b length:2];
}

static void putBE32(NSMutableData *d, uint32_t v) {
    const uint8_t b[4] = {(uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v};
    [d appendBytes:b length:4];
}

// An integer rate as an 80-bit extended, as AIFF's COMM holds it.
static void putExtended(NSMutableData *d, uint32_t rate) {
    int e = 31;
    while (e > 0 && !(rate & (1u << e))) e--;
    putBE16(d, (uint16_t)(16383 + e));
    const uint64_t mantissa = (uint64_t)rate << (63 - e);
    putBE32(d, (uint32_t)(mantissa >> 32));
    putBE32(d, (uint32_t)mantissa);
}

// An AIFF, or an AIFC of `compression`, of `frames` (packets, for ima4) and
// `bytes` silent bytes.
static NSData *aiff(const char *compression, uint16_t channels, uint32_t frames, uint16_t bits, uint32_t rate, uint32_t bytes) {
    NSMutableData *comm = [NSMutableData data];
    putBE16(comm, channels);
    putBE32(comm, frames);
    putBE16(comm, bits);
    putExtended(comm, rate);
    if (compression) {
        [comm appendBytes:compression length:4];
        [comm appendBytes:"\0\0" length:2];
    }
    NSMutableData *d = [NSMutableData data];
    const uint32_t form = 4 + (compression ? 12 : 0) + 8 + (uint32_t)comm.length + 16 + bytes;
    [d appendBytes:"FORM" length:4];
    putBE32(d, form);
    [d appendBytes:compression ? "AIFC" : "AIFF" length:4];
    if (compression) {
        [d appendBytes:"FVER" length:4];
        putBE32(d, 4);
        putBE32(d, 0xA2805140);
    }
    [d appendBytes:"COMM" length:4];
    putBE32(d, (uint32_t)comm.length);
    [d appendData:comm];
    [d appendBytes:"SSND" length:4];
    putBE32(d, 8 + bytes);
    putBE32(d, 0);
    putBE32(d, 0);
    [d increaseLengthBy:bytes];
    return d;
}

static void putBE64(NSMutableData *d, uint64_t v) {
    putBE32(d, (uint32_t)(v >> 32));
    putBE32(d, (uint32_t)v);
}

// A CAF of one description and `bytes` silent bytes.
static NSData *caf(Float64 rate, const char *format, uint32_t flags, uint32_t bpp, uint32_t fpp, uint32_t ch, uint32_t bits,
                   uint32_t bytes) {
    NSMutableData *d = [NSMutableData data];
    [d appendBytes:"caff" length:4];
    putBE16(d, 1);
    putBE16(d, 0);
    [d appendBytes:"desc" length:4];
    putBE64(d, 32);
    uint64_t r;
    memcpy(&r, &rate, 8);
    putBE64(d, r);
    [d appendBytes:format length:4];
    putBE32(d, flags);
    putBE32(d, bpp);
    putBE32(d, fpp);
    putBE32(d, ch);
    putBE32(d, bits);
    [d appendBytes:"data" length:4];
    putBE64(d, 4 + bytes);
    putBE32(d, 0);
    [d increaseLengthBy:bytes];
    return d;
}

// Frames of MPEG-1 layer III at 128 kbit/s, 44.1 kHz, mono, each its
// header and nothing but zeros: silence, with or without an ID3v2 tag
// before them.
static NSData *mp3(BOOL id3) {
    NSMutableData *d = [NSMutableData data];
    if (id3) {
        [d appendBytes:"ID3\x03\x00\x00\x00\x00\x00\x0a" length:10];
        [d increaseLengthBy:10];
    }
    for (int i = 0; i < 6; i++) {
        [d appendBytes:"\xff\xfb\x90\xc4" length:4];
        [d increaseLengthBy:417 - 4];
    }
    return d;
}

static NSData *msadpcm(void) {
    NSMutableData *extra = [NSMutableData data];
    const uint16_t cb = 32, perBlock = 500, coefficients = 7;
    const int16_t coef[14] = {256, 0, 512, -256, 0, 0, 192, 64, 240, 0, 460, -208, 392, -232};
    [extra appendBytes:&cb length:2];
    [extra appendBytes:&perBlock length:2];
    [extra appendBytes:&coefficients length:2];
    [extra appendBytes:coef length:sizeof coef];
    NSMutableData *d = [wav(2, 1, 22050, 4, 256, 22050 * 256 / 500, extra, YES, 1000, 512, 512) mutableCopy];
    // Each block's delta, 16: the first byte of a block is the predictor, 0.
    uint8_t *p = (uint8_t *)d.mutableBytes + d.length - 512;
    p[1] = 16, p[256 + 1] = 16;
    return d;
}

static NSData *imaadpcm(void) {
    const uint16_t extra[2] = {2, 505};
    return wav(0x11, 1, 22050, 4, 256, 22050 * 256 / 505, [NSData dataWithBytes:extra length:4], YES, 1010, 512, 512);
}

static NSData *extensible(void) {
    NSMutableData *extra = [NSMutableData data];
    const uint16_t cb = 22, valid = 16;
    const uint32_t mask = 4;
    [extra appendBytes:&cb length:2];
    [extra appendBytes:&valid length:2];
    [extra appendBytes:&mask length:4];
    [extra appendBytes:"\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71" length:16];
    return wav(0xFFFE, 1, 22050, 16, 2, 44100, extra, NO, 2205, 4410, 4410);
}

typedef struct {
    const char *name;
    NSData *(^make)(void);
    AudioFileTypeID hint, wrong;
    const char *extension;
} DPAudioFile;

// ------------------------------------------------------------------ answers

DP_CASE(fw_audio_format_refusals, behaviour) {
    // An extended audio file to set client formats on, and a RemoteIO unit
    // to set stream formats on: neither started.
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-fw-client.wav"];
    [pcmWav(1, 1, 22050, 16) writeToFile:path atomically:YES];
    ExtAudioFileRef ext = NULL;
    const OSStatus extOpen = ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], &ext);
    AudioComponentDescription cd = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &cd);
    AudioUnit unit = NULL;
    if (comp) AudioComponentInstanceNew(comp, &unit);
    FWTry(c, "fw.audiofiles.format.setup", ^{
        DPReport(c, "fw.audiofiles.format.setup", ext != NULL && unit != NULL, nil,
                 DPJObject(@"extOpen", FWJStatus(extOpen), @"remoteIO", DPJBool(unit != NULL), nil));
    });
    for (size_t i = 0; i < sizeof descriptions / sizeof descriptions[0]; i++) {
        const DPDescription *e = &descriptions[i];
        NSString *name = [NSString stringWithFormat:@"fw.audiofiles.format.%s", e->name];
        // A description that ends the process loses itself alone.
        if (!DPStep(c, name.UTF8String)) continue;
        FWTry(c, name.UTF8String, ^{
            NSString *ext_ = @"null", *io = @"null";
            if (ext) {
                const OSStatus st = ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat, sizeof e->d, &e->d);
                AudioStreamBasicDescription held;
                memset(&held, 0, sizeof held);
                UInt32 size = sizeof held;
                const OSStatus got = ExtAudioFileGetProperty(ext, kExtAudioFileProperty_ClientDataFormat, &size, &held);
                ext_ = DPJObject(@"status", FWJStatus(st), @"held", got == noErr ? FWJASBD(&held) : FWJStatus(got), nil);
            }
            if (unit) {
                const OSStatus st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                         &e->d, sizeof e->d);
                AudioStreamBasicDescription held;
                memset(&held, 0, sizeof held);
                UInt32 size = sizeof held;
                const OSStatus got = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                          &held, &size);
                io = DPJObject(@"status", FWJStatus(st), @"held", got == noErr ? FWJASBD(&held) : FWJStatus(got), nil);
            }
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"AudioQueueNewOutput", queueAnswer(&e->d),
                               @"AudioConverterNew.toPCM", converterAnswer(&e->d, &standard),
                               @"AudioConverterNew.fromPCM", converterAnswer(&standard, &e->d),
                               @"ExtAudioFile.ClientDataFormat", ext_, @"RemoteIO.StreamFormat.input0", io, nil));
        });
    }
    if (unit) AudioComponentInstanceDispose(unit);
    if (ext) ExtAudioFileDispose(ext);
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
}

static OSStatus readData(void *client, SInt64 position, UInt32 count, void *buffer, UInt32 *actual) {
    NSData *d = (__bridge NSData *)client;
    if (position < 0 || (uint64_t)position > d.length) {
        *actual = 0;
        return kAudioFileInvalidPacketOffsetError;
    }
    const UInt32 n = (UInt32)MIN((uint64_t)count, d.length - (uint64_t)position);
    memcpy(buffer, (const uint8_t *)d.bytes + position, n);
    *actual = n;
    return noErr;
}

static SInt64 dataSize(void *client) { return (SInt64)((__bridge NSData *)client).length; }

static NSString *fileAnswer(AudioFileID f) {
    UInt32 type = 0, size = sizeof type;
    AudioFileGetProperty(f, kAudioFilePropertyFileFormat, &size, &type);
    AudioStreamBasicDescription a;
    memset(&a, 0, sizeof a);
    size = sizeof a;
    const OSStatus fmt = AudioFileGetProperty(f, kAudioFilePropertyDataFormat, &size, &a);
    UInt64 packets = 0;
    size = sizeof packets;
    const OSStatus pk = AudioFileGetProperty(f, kAudioFilePropertyAudioDataPacketCount, &size, &packets);
    Float64 duration = 0;
    size = sizeof duration;
    const OSStatus du = AudioFileGetProperty(f, kAudioFilePropertyEstimatedDuration, &size, &duration);
    return DPJObject(@"type", FWJStatus((int32_t)type), @"format", fmt == noErr ? FWJASBD(&a) : FWJStatus(fmt),
                     @"packets", pk == noErr ? DPJUInt(packets) : FWJStatus(pk),
                     @"duration", du == noErr ? DPJDouble(duration) : FWJStatus(du), nil);
}

static NSString *callbacksAnswer(NSData *data, AudioFileTypeID hint) {
    AudioFileID f = NULL;
    const OSStatus st = AudioFileOpenWithCallbacks((__bridge void *)data, readData, NULL, dataSize, NULL, hint, &f);
    NSString *out = DPJObject(@"status", FWJStatus(st), @"file", f ? fileAnswer(f) : @"null", nil);
    if (f) AudioFileClose(f);
    return out;
}

@interface DPStreamListener : NSObject {
  @public
    NSMutableArray *properties;
    UInt32 packets;
    UInt32 bytes;
}
@end

@implementation DPStreamListener
@end

static void streamProperty(void *client, AudioFileStreamID stream, AudioFileStreamPropertyID id,
                           AudioFileStreamPropertyFlags *flags) {
    DPStreamListener *l = (__bridge DPStreamListener *)client;
    [l->properties addObject:FWJStatus((int32_t)id)];
}

static void streamPackets(void *client, UInt32 bytes, UInt32 packets, const void *data,
                          AudioStreamPacketDescription *descriptions) {
    DPStreamListener *l = (__bridge DPStreamListener *)client;
    l->packets += packets;
    l->bytes += bytes;
}

static NSString *streamAnswer(NSData *data, AudioFileTypeID hint) {
    DPStreamListener *l = [DPStreamListener new];
    l->properties = [NSMutableArray array];
    AudioFileStreamID s = NULL;
    const OSStatus open = AudioFileStreamOpen((__bridge void *)l, streamProperty, streamPackets, hint, &s);
    if (!s) return DPJObject(@"open", FWJStatus(open), nil);
    const OSStatus parse = AudioFileStreamParseBytes(s, (UInt32)data.length, data.bytes, 0);
    AudioStreamBasicDescription a;
    memset(&a, 0, sizeof a);
    UInt32 size = sizeof a;
    const OSStatus fmt = AudioFileStreamGetProperty(s, kAudioFileStreamProperty_DataFormat, &size, &a);
    AudioFileStreamClose(s);
    return DPJObject(@"open", FWJStatus(open), @"parse", FWJStatus(parse), @"properties", DPJArray(l->properties),
                     @"packets", DPJUInt(l->packets), @"bytes", DPJUInt(l->bytes),
                     @"format", fmt == noErr ? FWJASBD(&a) : FWJStatus(fmt), nil);
}

static NSString *urlAnswers(NSData *data, const char *extension, AudioFileTypeID hint) {
    NSString *path = [[NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-fw-audio"]
        stringByAppendingPathExtension:[NSString stringWithUTF8String:extension]];
    [data writeToFile:path atomically:YES];
    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:path];
    AudioFileID f = NULL;
    const OSStatus st = AudioFileOpenURL(url, kAudioFileReadPermission, hint, &f);
    NSString *file = DPJObject(@"status", FWJStatus(st), @"file", f ? fileAnswer(f) : @"null", nil);
    if (f) AudioFileClose(f);
    ExtAudioFileRef ext = NULL;
    const OSStatus es = ExtAudioFileOpenURL(url, &ext);
    NSString *extJSON = DPJObject(@"status", FWJStatus(es), nil);
    if (ext) {
        AudioStreamBasicDescription a;
        memset(&a, 0, sizeof a);
        UInt32 size = sizeof a;
        const OSStatus fmt = ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &size, &a);
        SInt64 frames = 0;
        size = sizeof frames;
        const OSStatus fr = ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileLengthFrames, &size, &frames);
        extJSON = DPJObject(@"status", FWJStatus(es), @"format", fmt == noErr ? FWJASBD(&a) : FWJStatus(fmt),
                            @"frames", fr == noErr ? DPJInt(frames) : FWJStatus(fr), nil);
        ExtAudioFileDispose(ext);
    }
    SystemSoundID sound = 0;
    const OSStatus ss = AudioServicesCreateSystemSoundID(url, &sound);
    if (sound) AudioServicesDisposeSystemSoundID(sound);
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    return DPJObject(@"AudioFileOpenURL", file, @"ExtAudioFileOpenURL", extJSON,
                     @"AudioServicesCreateSystemSoundID", DPJObject(@"status", FWJStatus(ss), @"made", DPJBool(sound != 0), nil),
                     nil);
}

static NSString *playerAnswer(NSData *data) {
    DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    Class cls = NSClassFromString(@"AVAudioPlayer");
    if (!cls) return @"null";
    NSError *e = nil;
    AVAudioPlayer *p = [(AVAudioPlayer *)[cls alloc] initWithData:data error:&e];
    return DPJObject(@"made", DPJBool(p != nil), @"domain", DPJStr(e.domain), @"code", e ? FWJStatus((int32_t)e.code) : @"null",
                     @"duration", p ? DPJDouble(p.duration) : @"null", @"channels", p ? DPJUInt(p.numberOfChannels) : @"null",
                     nil);
}

DP_CASE(fw_audio_file_answers, behaviour) {
    NSData *pcm16 = pcmWav(1, 1, 22050, 16);
    const DPAudioFile files[] = {
        {"wav.pcm8", ^{ return pcmWav(1, 1, 22050, 8); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.pcm16", ^{ return pcm16; }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.pcm24.44100.2", ^{ return pcmWav(1, 2, 44100, 24); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.float32", ^{ return pcmWav(3, 1, 22050, 32); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.extensible16", ^{ return extensible(); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.msadpcm", ^{ return msadpcm(); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.imaadpcm", ^{ return imaadpcm(); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.mulaw", ^{ return pcmWav(7, 1, 8000, 8); }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.truncatedHeader", ^{ return [pcm16 subdataWithRange:NSMakeRange(0, 20)]; }, kAudioFileWAVEType,
         kAudioFileAIFFType, "wav"},
        {"wav.dataLongerThanFile", ^{ return wav(1, 1, 22050, 16, 2, 44100, nil, NO, 1000, 100000, 2000); },
         kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"wav.noDataChunk", ^{ return [pcm16 subdataWithRange:NSMakeRange(0, 36)]; }, kAudioFileWAVEType,
         kAudioFileAIFFType, "wav"},
        {"aiff.pcm16", ^{ return aiff(NULL, 1, 2205, 16, 22050, 4410); }, kAudioFileAIFFType, kAudioFileWAVEType, "aiff"},
        {"aifc.sowt", ^{ return aiff("sowt", 1, 2205, 16, 22050, 4410); }, kAudioFileAIFCType, kAudioFileWAVEType, "aifc"},
        {"aifc.ima4", ^{ return aiff("ima4", 1, 4, 16, 22050, 4 * 34); }, kAudioFileAIFCType, kAudioFileWAVEType, "aifc"},
        {"caf.ima4", ^{ return caf(44100, "ima4", 0, 34, 64, 1, 0, 8 * 34); }, kAudioFileCAFType, kAudioFileWAVEType, "caf"},
        {"caf.lpcm16", ^{ return caf(22050, "lpcm", 2, 2, 1, 1, 16, 4410); }, kAudioFileCAFType, kAudioFileWAVEType, "caf"},
        {"adts.aac", ^{ return [NSData dataWithBytes:fw_aac_adts length:sizeof fw_aac_adts]; }, kAudioFileAAC_ADTSType,
         kAudioFileWAVEType, "aac"},
        {"m4a.aac", ^{ return [NSData dataWithBytes:fw_aac_m4a length:sizeof fw_aac_m4a]; }, kAudioFileM4AType,
         kAudioFileWAVEType, "m4a"},
        {"mp3.plain", ^{ return mp3(NO); }, kAudioFileMP3Type, kAudioFileWAVEType, "mp3"},
        {"mp3.id3", ^{ return mp3(YES); }, kAudioFileMP3Type, kAudioFileWAVEType, "mp3"},
        {"ogg.header", ^{
             NSMutableData *d = [NSMutableData dataWithBytes:"OggS\x00\x02" length:6];
             [d increaseLengthBy:22];
             [d appendBytes:"\x01\x1e\x01vorbis" length:9];
             [d increaseLengthBy:64];
             return (NSData *)d;
         }, 0, kAudioFileWAVEType, "ogg"},
        {"empty", ^{ return [NSData data]; }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
        {"garbage", ^{
             NSMutableData *d = [NSMutableData dataWithLength:64];
             memset(d.mutableBytes, 0x55, 64);
             return (NSData *)d;
         }, kAudioFileWAVEType, kAudioFileAIFFType, "wav"},
    };
    for (size_t i = 0; i < sizeof files / sizeof files[0]; i++) {
        const DPAudioFile *f = &files[i];
        NSString *name = [NSString stringWithFormat:@"fw.audiofiles.file.%s", f->name];
        // A reader that dies on a file loses that file alone.
        if (!DPStep(c, name.UTF8String)) continue;
        FWTry(c, name.UTF8String, ^{
            NSData *data = f->make();
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"length", DPJUInt(data.length),
                               @"callbacks.hint", callbacksAnswer(data, f->hint),
                               @"callbacks.noHint", callbacksAnswer(data, 0),
                               @"callbacks.wrongHint", callbacksAnswer(data, f->wrong),
                               @"stream.hint", streamAnswer(data, f->hint),
                               @"stream.noHint", streamAnswer(data, 0),
                               @"url", urlAnswers(data, f->extension, f->hint),
                               @"AVAudioPlayer.initWithData", playerAnswer(data), nil));
        });
    }
}
