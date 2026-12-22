// Widths across the boundary, AudioToolbox's: a property's data is laid out
// as the caller's compiler lays its type out, and a file stream's and a
// file's are asked of a WAV made here. A frame-and-packet translation is two
// SInt64 and a UInt32, twenty bytes to the caller (a long long aligned to
// four) and twenty-four to the host; a byte-and-packet translation has a
// UInt32 of flags besides and is twenty-four on both; a format list's item is
// an AudioStreamBasicDescription and a tag, forty-four bytes to the caller and
// forty-eight to the host. What each size is said to be, and what is written
// into a fence of the caller's size.

#import <AudioToolbox/AudioToolbox.h>

#import "devprobe.h"

// A second of 8 kHz mono 16-bit PCM, silent, as a WAV.
static NSData *silentWav(void) {
    const uint32_t frames = 8000, bytes = frames * 2;
    NSMutableData *d = [NSMutableData dataWithLength:44 + bytes];
    uint8_t *p = d.mutableBytes;
    const uint32_t riff = 36 + bytes, fmt = 16, rate = 8000, byte_rate = 16000, data = bytes;
    const uint16_t pcm = 1, channels = 1, align = 2, bits = 16;
    memcpy(p, "RIFF", 4); memcpy(p + 4, &riff, 4); memcpy(p + 8, "WAVE", 4);
    memcpy(p + 12, "fmt ", 4); memcpy(p + 16, &fmt, 4); memcpy(p + 20, &pcm, 2);
    memcpy(p + 22, &channels, 2); memcpy(p + 24, &rate, 4); memcpy(p + 28, &byte_rate, 4);
    memcpy(p + 32, &align, 2); memcpy(p + 34, &bits, 2);
    memcpy(p + 36, "data", 4); memcpy(p + 40, &data, 4);
    return d;
}

static void streamProperty(void *client, AudioFileStreamID stream, AudioFileStreamPropertyID id,
                           AudioFileStreamPropertyFlags *flags) {}
static void streamPackets(void *client, UInt32 bytes, UInt32 packets, const void *data,
                          AudioStreamPacketDescription *descriptions) {}

typedef OSStatus (^DPPropertyInfo)(UInt32 id, UInt32 *size);
typedef OSStatus (^DPProperty)(UInt32 id, UInt32 *size, void *data);

// One property: the size its info says, and the property asked with `size`
// into a fence shown `shown` bytes wide, eight bytes `in` at `at` (the
// question a translation asks: a frame's packet is asked of mPacket, at 8,
// the rest of their first member). `ok` is whether the status is `want`: a
// stream has no format list, and the device says kAudioFileStreamError_
// ValueUnknown for it.
static void property(DPCase *c, const char *name, UInt32 id, UInt32 size, size_t shown, const void *in,
                     size_t at, OSStatus want, DPPropertyInfo info, DPProperty get) {
    UInt32 said = 0;
    OSStatus info_status = info(id, &said);
    DPFence f;
    uint8_t *slot = DPFenceArm(&f);
    if (in) memcpy(slot + at, in, 8);
    UInt32 n = size;
    OSStatus status = get(id, &n, slot);
    DPReport(c, name, status == want, DPFenceHex(&f, shown),
             DPJObject(@"infoStatus", DPJInt(info_status), @"infoSize", DPJUInt(said),
                       @"status", DPJInt(status), @"size", DPJUInt(n), nil));
}

static void properties(DPCase *c, const char *prefix, OSStatus format_list, DPPropertyInfo info,
                       DPProperty get) {
    char name[96];
    const SInt64 packet = 3, byte = 100;
    snprintf(name, sizeof name, "%s.PacketToFrame:3", prefix);
    property(c, name, kAudioFilePropertyPacketToFrame, sizeof(AudioFramePacketTranslation), 24, &packet, 8,
             noErr, info, get);
    snprintf(name, sizeof name, "%s.FrameToPacket:3", prefix);
    property(c, name, kAudioFilePropertyFrameToPacket, sizeof(AudioFramePacketTranslation), 24, &packet, 0,
             noErr, info, get);
    snprintf(name, sizeof name, "%s.ByteToPacket:100", prefix);
    property(c, name, kAudioFilePropertyByteToPacket, sizeof(AudioBytePacketTranslation), 28, &byte, 0, noErr,
             info, get);
    snprintf(name, sizeof name, "%s.FormatList", prefix);
    property(c, name, kAudioFilePropertyFormatList, sizeof(AudioFormatListItem), 48, NULL, 0, format_list, info,
             get);
    snprintf(name, sizeof name, "%s.DataFormat", prefix);
    property(c, name, kAudioFilePropertyDataFormat, sizeof(AudioStreamBasicDescription), 44, NULL, 0, noErr,
             info, get);
}

DP_CASE(audio_file_stream_properties, abi) {
    NSData *wav = silentWav();
    AudioFileStreamID stream = NULL;
    OSStatus st = AudioFileStreamOpen(NULL, streamProperty, streamPackets, kAudioFileWAVEType, &stream);
    if (st == noErr) st = AudioFileStreamParseBytes(stream, (UInt32)wav.length, wav.bytes, 0);
    if (st != noErr || !stream) {
        DPReport(c, "AudioFileStream.open", NO, nil, DPJObject(@"status", DPJInt(st), nil));
        return;
    }
    properties(c, "AudioFileStream", kAudioFileStreamError_ValueUnknown,
               ^OSStatus(UInt32 id, UInt32 *size) { return AudioFileStreamGetPropertyInfo(stream, id, size, NULL); },
               ^OSStatus(UInt32 id, UInt32 *size, void *data) {
                   return AudioFileStreamGetProperty(stream, id, size, data);
               });
    AudioFileStreamClose(stream);
}

DP_CASE(audio_file_properties, abi) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe.wav"];
    [silentWav() writeToFile:path atomically:YES];
    AudioFileID file = NULL;
    OSStatus st = AudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], kAudioFileReadPermission,
                                   kAudioFileWAVEType, &file);
    if (st != noErr || !file) {
        DPReport(c, "AudioFile.open", NO, nil, DPJObject(@"status", DPJInt(st), nil));
        return;
    }
    properties(c, "AudioFile", noErr,
               ^OSStatus(UInt32 id, UInt32 *size) { return AudioFileGetPropertyInfo(file, id, size, NULL); },
               ^OSStatus(UInt32 id, UInt32 *size, void *data) { return AudioFileGetProperty(file, id, size, data); });
    AudioFileClose(file);
}
