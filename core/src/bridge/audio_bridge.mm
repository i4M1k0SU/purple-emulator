// CoreAudio: AudioSession, AudioUnit, AudioFile, AudioQueue and ExtAudioFile.
//
// The struct layouts are the interesting part. CoreAudio's descriptor structs
// are mostly all-UInt32 and so cross unchanged, but the three that carry
// pointers do not:
//
//   AudioBuffer            guest 12 bytes   host 16 (8-byte aligned mData)
//   AURenderCallbackStruct guest  8 bytes   host 16
//   AudioQueueBuffer       guest 28 bytes   host 48
//
// Those are rebuilt on the host side rather than aliased through the window --
// except AudioQueueBuffer, which travels the other way: the guest holds it for
// the life of the queue and writes samples into it, so the guest's copy is the
// real one and the host's is filled from it at the moment it is enqueued.
#include <Foundation/Foundation.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <vector>

#include <mutex>
#include <os/lock.h>
#include <algorithm>
#include "ios32/bridge_sym.h"
#include "ios32/al_engine.h"
#include "ios32/audio_bridge.h"
#include "ios32/audio_mute.h"
#include "ios32/libc_bridge.h"
#include "ios32/objc_bridge.h"
#include <AudioToolbox/AudioToolbox.h>

// Both hosts define these, because both link this file and only one of them
// has an audio unit: the analysis host would otherwise fail to link over a
// setting it never uses.
namespace ios32 {
namespace {

// The fill target for a render queue, in milliseconds. See the header for why
// this is a person's choice rather than a constant, and pumpChannel for what
// the number does to what they hear.
//
// Deliberately not the function-local static it replaces. One process runs
// many guests in turn, and a static read at the first pump would hand every
// later launch the first one's depth -- so the setting would appear to work
// exactly until someone changed it without quitting, which is every time.
std::atomic<long> g_queue_ms{100};

// Ten at the bottom, which the launcher offers as its shortest: a depth
// below one slice is still served, since the pump fills at least a pull and a
// slice whatever the target says, so the floor is the person's choice rather
// than something this has to guard. A thousand at the top is for IOS32_AQUEUE
// calibration, not for the picker.
long clampQueueMs(long ms) {
    if (ms < 10) ms = 10;
    if (ms > 1000) ms = 1000;
    return ms;
}

// IOS32_AQUEUE in milliseconds, or -1 when it is not set. Read once: nothing
// changes an environment mid-process, and this is asked on every pump.
long queueEnvMs() {
    static const long ms = [] {
        const char* v = getenv("IOS32_AQUEUE");
        return v ? strtol(v, nullptr, 10) : -1;
    }();
    return ms;
}

}  // namespace

// A linear PCM description put the way today's CoreAudio takes one. Answers
// whether it changed anything.
//
// A packed one whose frame size is not its channels times its sample size is
// put right by the packed rule. CoreAudio of the era took such a description;
// today's refuses it with 'fmt?', and a queue that is refused is never made:
// every buffer the guest then asks for is null. The packed reading is the
// right one, because a mixer that asks this way writes its samples back to
// back.
//
// And a packet of linear PCM is one frame. A guest that says its packets are
// the 1024 frames it fills a buffer with -- 4096 bytes a packet of 16-bit
// stereo -- was given its queue by the system it was written for, which read
// the samples by the frame and never looked at the packet; today's answers
// -50 and the app has no sound and, where it does not check, a null queue to
// fall over. The frame is unchanged and so is every byte the guest writes.
//
// Neither is what iOS 9 does: an iPhone 5 on 9.0.2 refuses the packed one
// with 'fmt?' and the 1024-frame packet with -50, as today's does, and an
// unpacked one of no frame size with 'fmt?' (tools/devprobe, the lines
// fw.audiofiles.format.lpcm.s16.44100.2.*). Both are kept for the games
// whose only sound they are; what the guest was told by the
// system it was written for is not on record.
//
// A non-interleaved description is a buffer a channel, and its frame is the
// one channel's sample: two bytes for 16-bit stereo. That is how the device
// takes it and how today's CoreAudio does; reading it as the channels side
// by side made it four, which both refuse with 'fmt?'.
// The descriptions of a compressed buffer that describe something.
//
// A description is where a packet starts in the buffer and how many bytes it
// is, and a queue of a compressed format decodes by them. One that says no
// bytes is not a packet, and AudioToolbox does not survive a buffer of them:
// AudioQueueStart primes the queue, the converter's thread is handed packets
// of nothing and spins in the decoder, and the reset the start goes on to
// waits for that thread on a lock it never gives up. Measured outside Purple
// Emulator, with an MP3 queue and two buffers of sixty-four descriptions:
// all of them empty, half of them, or as few as eight, and the start does
// not return; sixty-four of two hundred bytes each, and it does.
//
// A guest gets there without meaning to. It reads packets from an audio file
// into the buffer and enqueues what the read left in its in-out arguments,
// without looking at the status: when the file was never opened, that is the
// full count it asked for, over descriptions nobody wrote. So an empty
// description is dropped before the queue sees it, and so is one that names
// bytes the buffer was not filled with, which is no more a packet. The rest
// keep their order. What the caller does with a buffer that has none left is
// the caller's; see _AudioQueueEnqueueBuffer.
uint32_t keepPlayablePackets(AudioStreamPacketDescription* descs, uint32_t count,
                             uint32_t filled) {
    uint32_t kept = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const AudioStreamPacketDescription d = descs[i];
        if (!d.mDataByteSize || d.mStartOffset < 0 ||
            static_cast<uint64_t>(d.mStartOffset) + d.mDataByteSize > filled)
            continue;
        descs[kept++] = d;
    }
    return kept;
}

bool normalisePackedPCM(AudioStreamBasicDescription& f) {
    if (f.mFormatID != kAudioFormatLinearPCM || !f.mChannelsPerFrame || !f.mBitsPerChannel)
        return false;
    bool changed = false;
    const UInt32 sample = (f.mBitsPerChannel + 7) / 8;
    const bool planar = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved;
    if (f.mFormatFlags & kAudioFormatFlagIsPacked) {
        const UInt32 frame = (planar ? 1 : f.mChannelsPerFrame) * sample;
        if (f.mBytesPerFrame != frame) {
            f.mBytesPerFrame = frame;
            changed = true;
        }
    } else if (!f.mBytesPerFrame) {
        // No frame size at all: the channels side by side, or one channel's
        // sample where each has a buffer of its own.
        f.mBytesPerFrame = planar ? sample : f.mChannelsPerFrame * sample;
        changed = true;
    }
    if (f.mFramesPerPacket != 1 || f.mBytesPerPacket != f.mBytesPerFrame) {
        f.mFramesPerPacket = 1;
        f.mBytesPerPacket = f.mBytesPerFrame;
        changed = true;
    }
    return changed;
}

// A linear PCM queue described with no sample rate is made at 44100 Hz.
// That is what an iPhone 5 on iOS 9 does -- it makes the queue and the
// description it holds says 44100 -- where today's AudioQueueNewOutput
// answers -50. True when it filled the rate in.
bool giveQueueItsRate(AudioStreamBasicDescription& f) {
    if (f.mFormatID != kAudioFormatLinearPCM || f.mSampleRate != 0) return false;
    f.mSampleRate = 44100;
    return true;
}

// A packed linear PCM description that gives no sample size is given the
// one its frame says: a channel's share of the frame, eight bits to the byte
// -- 16 for four bytes a frame of stereo, or for two bytes a frame where
// each channel has a buffer of its own. True when it filled the size in.
//
// A loader written after Apple's OpenAL sample sets a client format of
// 16-bit PCM on an ExtAudioFile and copies the sample size from the file's
// own format, which a file of 16-bit PCM gives as 16 and a file of AAC as 0.
// Today's ExtAudioFile refuses the description with 'fmt?', and so does an
// iPhone 5 on iOS 9.0.2 asked with a file of PCM by a program linked against
// SDK 3.1, 6.1, 7.1, 8.4 or 9.0 (tools/devprobe, the line
// fw.audiofiles.format.lpcm.bits0.44100.2); what the system the loader was
// written for answered is not on record. A guest that loads every sound it
// has that way, from files of AAC, filled no buffer here; it reads what
// comes back as 16-bit samples -- the frame it described, which it hands to
// OpenAL as AL_FORMAT_MONO16 or STEREO16 -- so that is what it is given, as
// normalisePackedPCM keeps a queue's frame for the games whose only sound it
// is.
bool givePackedPCMItsSampleSize(AudioStreamBasicDescription& f) {
    if (f.mFormatID != kAudioFormatLinearPCM || f.mBitsPerChannel || !f.mChannelsPerFrame ||
        !f.mBytesPerFrame || !(f.mFormatFlags & kAudioFormatFlagIsPacked))
        return false;
    const UInt32 sharing =
        (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : f.mChannelsPerFrame;
    if (f.mBytesPerFrame % sharing) return false;
    f.mBitsPerChannel = 8 * (f.mBytesPerFrame / sharing);
    return true;
}

// How many bytes an AudioSession property is to a 32-bit caller, by
// AudioSession.h as iOS 9's SDK has it, or 0 for an identifier that header
// does not define -- which the device answers with 'pty?'
// (kAudioSessionUnsupportedPropertyError), from the size call and the get
// alike. The two sample rates are Float64s; every other property is four
// bytes, a reference included, which is eight here.
uint32_t audioSessionPropertyGuestSize(uint32_t id) {
    switch (id) {
        case 'hwsr': case 'chsr':
            return 8;
        case 'iobd': case 'acat': case 'roch': case 'chic': case 'choc': case 'chov':
        case 'cilt': case 'colt': case 'chbd': case 'othr': case 'ovrd': case 'aiav':
        case 'died': case 'duck': case 'cmix': case 'cspk': case 'cblu': case 'type':
        case 'mode': case 'srcs': case 'dsts': case 'isrc': case 'odst': case 'igav':
        case 'igsc': case 'crar': case 'rout':
            return 4;
        default:
            return 0;
    }
}

// The sample rate of a session, as an iPhone 5 on iOS 9.0.2 runs its
// hardware at it (tools/devprobe, fw.audiosession.rate.c and .objc, linked
// against SDK 9.0 and against SDK 4.3 alike; the lines are
// tests/data/device_audiosession_iphone5_ios9.txt). The C API's current rate
// ('chsr') and AVAudioSession's -sampleRate say the same, and so do the two
// preferences, whichever of the two APIs the rate was preferred through.
//
// While the session is active the rate is the one preferred, as far as the
// hardware goes. Under PlayAndRecord a preference of 16000, 8000, 22050 or
// 44100 was run at as it was; under MediaPlayback 22050 and 44100 were, and
// 16000 and 8000 were run at 22050. So the hardware goes down to 8000 for a
// session that records and to 22050 for one that only plays, and a lower
// preference is run at that. RecordAudio was not asked and is taken to be
// PlayAndRecord. A session that prefers no rate runs at 44100; above 44100
// nothing was asked, and a preference is run at as it is up to 48000. A
// preference made while the session is active is the rate at once.
//
// While the session is not active the rate is the one the hardware was left
// at, and a preference changes nothing until the session is made active:
// 44100 from the start of the process, 44100 again once a session that
// records is let go -- it gives the input back -- and the rate it ran at once
// one that only plays is: MediaPlayback let go at 22050 stays at 22050.
bool audioSessionCategoryRecords(uint32_t category) {
    return category == 'reca' || category == 'plar';  // RecordAudio, PlayAndRecord
}

double audioSessionActiveRate(double preferred, uint32_t category) {
    if (!(preferred > 0)) return 44100.0;
    const double lowest = audioSessionCategoryRecords(category) ? 8000.0 : 22050.0;
    return std::min(std::max(preferred, lowest), 48000.0);
}

double audioSessionRateLetGo(double preferred, uint32_t category) {
    return audioSessionCategoryRecords(category) ? 44100.0
                                                 : audioSessionActiveRate(preferred, category);
}

// The guest's session made. On an iPhone 5 on iOS 9.0.2 a process that has
// only asked for +[AVAudioSession sharedInstance] is answered by the C API as
// one that called AudioSessionInitialize -- noErr and the values, from
// AudioSessionGetProperty, AudioSessionGetPropertySize and
// AudioSessionSetProperty alike -- where before it all three are '!ini' and
// AudioSessionSetProperty changes nothing (fw.audiosession.implicit.froma and
// .fromb, linked against SDK 9.0 and 4.3; loading AVFoundation alone makes
// nothing). A guest of iOS 4 that begins its session through AVAudioSession and
// then asks the C API takes the '!ini' for a failure, throws and dies.
void AudioBridge::sessionMade() { session_initialised_ = true; }

uint32_t AudioBridge::sessionRefusal(uint32_t id) const {
    if (!session_initialised_) return '!ini';  // kAudioSessionNotInitialized
    if (!audioSessionPropertyGuestSize(id)) return 'pty?';  // kAudioSessionUnsupportedPropertyError
    return 0;
}

void AudioBridge::preferGuestRate(double rate) { guest_preferred_rate_ = rate; }

// The rate is the rule's (audioSessionActiveRate) while the guest's session is
// active, and what the hardware was left at while it is not. Kept apart from
// the host's session, whose rate is whatever the phone the launcher runs on
// chose: a speech recogniser that prefers 16000, makes its session active and
// checks the current rate was told 48000 and would not start. What the guest
// then plays and records is at the rate it asks its queue or its unit for,
// and those convert to the host's; see docs/audio.md.
void AudioBridge::sessionWentActiveIn(bool active, uint32_t category) {
    if (guest_session_active_ && !active)
        guest_rate_let_go_ = static_cast<float>(audioSessionRateLetGo(guest_preferred_rate_, category));
    guest_session_active_ = active;
}

double AudioBridge::sessionRateIn(uint32_t category) const {
    return guest_session_active_ ? audioSessionActiveRate(guest_preferred_rate_, category)
                                 : static_cast<double>(guest_rate_let_go_);
}

void AudioBridge::guestSessionWentActive(bool active) {
    sessionWentActiveIn(active, guestSessionCategory());
}

// See audio_bridge.h.
uint32_t audioIoFrames(double preferred_seconds, double rate) {
    if (!(preferred_seconds > 0) || !(rate > 0)) return 1024;
    const double frames = preferred_seconds * rate;
    uint32_t n = 32;
    while (n < 4096 && frames > 1.5 * n) n *= 2;
    return n;
}
uint32_t audioSliceOfIo(uint32_t io_frames, double session_rate, double rate) {
    if (!(session_rate > 0) || !(rate > 0)) return io_frames;
    return std::max(1u, static_cast<uint32_t>(std::lround(io_frames * rate / session_rate)));
}
uint32_t AudioBridge::guestIoFrames() const {
    return audioIoFrames(guest_preferred_io_, guestSessionRate());
}
double AudioBridge::guestIoDuration() const { return guestIoFrames() / guestSessionRate(); }

double AudioBridge::guestSessionRate() const { return sessionRateIn(guestSessionCategory()); }

// What AudioServicesCreateSystemSoundID says when it makes no sound. The
// device answers kSystemSoundUnspecifiedError (-1500) for a file it cannot
// read, an Ogg file and bytes of no format alike; today's AudioToolbox says
// why -- -50, 'typ?' -- and a guest of the era was only ever told -1500.
int32_t systemSoundStatus(int32_t st) {
    return st == 0 ? 0 : -1500;
}

// Whether a file's first bytes are an Ogg page's. iOS 9's AudioFile reads no
// Ogg file: every open of one, by a path, by the guest's own reader or
// through ExtAudioFile, is 'typ?' (kAudioFileUnsupportedFileTypeError) on
// the device. Today's AudioFile knows the container and answers otherwise --
// -50 for the probe's header alone -- so such a file is refused before the
// framework is asked.
bool audioBytesAreOgg(const uint8_t* head, size_t n) {
    return n >= 4 && head[0] == 'O' && head[1] == 'g' && head[2] == 'g' && head[3] == 'S';
}

namespace {
std::atomic<bool> g_taptic{false};
}  // namespace

void audioSetTapticFeedback(bool on) {
    g_taptic.store(on, std::memory_order_relaxed);
}

bool audioTapticFeedback() {
    return g_taptic.load(std::memory_order_relaxed);
}

// Whether this sound was a request to vibrate, answered with a tap.
//
// Returns true when it has been handled. The generator is kept and prepared:
// UIImpactFeedbackGenerator warms the engine on -prepare and goes cold again
// after a moment, and a game asking for feedback on a beat asks repeatedly --
// so preparing after each tap is what keeps the next one immediate.
bool AudioBridge::playAsTaptic(uint32_t sound) {
#if TARGET_OS_IPHONE
    if (!g_taptic.load(std::memory_order_relaxed)) return false;
    if (sound != 4095 && sound != 1352) return false;
    dispatch_async(dispatch_get_main_queue(), ^{
      static UIImpactFeedbackGenerator* tap = nil;
      if (!tap) {
          tap = [[UIImpactFeedbackGenerator alloc]
              initWithStyle:UIImpactFeedbackStyleMedium];
      }
      [tap impactOccurred];
      [tap prepare];
    });
    return true;
#else
    (void)sound;
    return false;
#endif
}

void audioSetQueueDepthMs(long ms) {
    if (queueEnvMs() >= 0) return;
    g_queue_ms.store(clampQueueMs(ms), std::memory_order_relaxed);
}

long audioQueueDepthMs() {
    const long env = queueEnvMs();
    return env >= 0 ? clampQueueMs(env)
                    : g_queue_ms.load(std::memory_order_relaxed);
}

// What an audio unit says the stream format of one of its inputs is. Asked of
// the unit rather than assumed; see AudioBridge::syncChannelFormat, which is
// what it is asked for. Here, outside the half built for the phone, so that
// `m32run --unitformat` asks a Mac's output unit the same way.
bool unitInputFormat(void* unit, uint32_t element, UnitFormat* out) {
    if (!unit || !out) return false;
    AudioStreamBasicDescription f = {};
    UInt32 size = sizeof f;
    if (AudioUnitGetProperty(static_cast<AudioUnit>(unit), kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, element, &f, &size) != noErr ||
        size < sizeof f || !f.mBytesPerFrame || !f.mChannelsPerFrame) {
        return false;
    }
    out->sample_rate = f.mSampleRate;
    out->format_id = f.mFormatID;
    out->flags = f.mFormatFlags;
    out->bytes_per_frame = f.mBytesPerFrame;
    out->channels = f.mChannelsPerFrame;
    out->bits = f.mBitsPerChannel;
    return true;
}
// See audio_bridge.h.
struct PacketDecoder::State {
    AudioStreamBasicDescription packets = {}, samples = {};
    AudioConverterRef converter = nullptr;
    // What is left of the packets a decode was given, for the converter to take.
    const uint8_t* at = nullptr;
    uint32_t left = 0;
};
PacketDecoder::PacketDecoder() : state_(std::make_unique<State>()) {}
PacketDecoder::~PacketDecoder() {
    if (state_->converter) AudioConverterDispose(state_->converter);
}
std::unique_ptr<PacketDecoder> PacketDecoder::make(const void* format) {
    if (!format) return nullptr;
    std::unique_ptr<PacketDecoder> d(new PacketDecoder());
    AudioStreamBasicDescription& in = d->state_->packets;
    memcpy(&in, format, sizeof in);
    if (in.mFormatID == kAudioFormatLinearPCM || !(in.mSampleRate > 0) || !in.mBytesPerPacket ||
        !in.mFramesPerPacket || !in.mChannelsPerFrame || in.mChannelsPerFrame > 8) {
        return nullptr;
    }
    AudioStreamBasicDescription& out = d->state_->samples;
    out.mSampleRate = in.mSampleRate;
    out.mFormatID = kAudioFormatLinearPCM;
    out.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    out.mChannelsPerFrame = in.mChannelsPerFrame;
    out.mBitsPerChannel = 16;
    out.mBytesPerFrame = out.mBytesPerPacket = 2 * in.mChannelsPerFrame;
    out.mFramesPerPacket = 1;
    if (AudioConverterNew(&in, &out, &d->state_->converter) != noErr) return nullptr;
    return d;
}
uint32_t PacketDecoder::packetBytes() const { return state_->packets.mBytesPerPacket; }
uint32_t PacketDecoder::packetFrames() const { return state_->packets.mFramesPerPacket; }
uint32_t PacketDecoder::channels() const { return state_->packets.mChannelsPerFrame; }
double PacketDecoder::sampleRate() const { return state_->packets.mSampleRate; }
const void* PacketDecoder::format() const { return &state_->packets; }
int PacketDecoder::giveTo(void* unit, uint32_t element) const {
    return AudioUnitSetProperty(static_cast<AudioUnit>(unit), kAudioUnitProperty_StreamFormat,
                                kAudioUnitScope_Input, element, &state_->samples,
                                sizeof state_->samples);
}
void PacketDecoder::decode(const uint8_t* packets, size_t bytes, std::vector<uint8_t>* samples) {
    State& s = *state_;
    s.at = packets;
    s.left = static_cast<uint32_t>(bytes / s.packets.mBytesPerPacket);
    UInt32 frames = s.left * s.packets.mFramesPerPacket;
    samples->assign(static_cast<size_t>(frames) * s.samples.mBytesPerFrame, 0);
    if (!frames) return;
    AudioBufferList out = {};
    out.mNumberBuffers = 1;
    out.mBuffers[0].mNumberChannels = s.samples.mChannelsPerFrame;
    out.mBuffers[0].mDataByteSize = static_cast<UInt32>(samples->size());
    out.mBuffers[0].mData = samples->data();
    // Out of packets is said with a status and not with none and noErr, which
    // the converter would take for the end of the stream: the next slice goes
    // on from this one.
    constexpr OSStatus kNoMoreNow = 'more';
    AudioConverterFillComplexBuffer(
        s.converter,
        [](AudioConverterRef, UInt32* count, AudioBufferList* list, AudioStreamPacketDescription** described,
           void* user) -> OSStatus {
            State& st = *static_cast<State*>(user);
            if (described) *described = nullptr;
            const UInt32 n = std::min<UInt32>(*count, st.left);
            *count = n;
            list->mBuffers[0].mNumberChannels = st.packets.mChannelsPerFrame;
            list->mBuffers[0].mDataByteSize = n * st.packets.mBytesPerPacket;
            list->mBuffers[0].mData = const_cast<uint8_t*>(st.at);
            st.at += static_cast<size_t>(n) * st.packets.mBytesPerPacket;
            st.left -= n;
            return n ? noErr : kNoMoreNow;
        },
        &s, &frames, &out, nullptr);
}

bool unitIsConverter(void* unit) {
    if (!unit) return false;
    AudioComponentDescription desc = {};
    AudioComponent comp = AudioComponentInstanceGetComponent(static_cast<AudioUnit>(unit));
    return comp && AudioComponentGetDescription(comp, &desc) == noErr &&
           desc.componentType == kAudioUnitType_FormatConverter &&
           desc.componentSubType == kAudioUnitSubType_AUConverter;
}

bool UnitFormat::planar() const {
    return (flags & kAudioFormatFlagIsNonInterleaved) != 0;
}
bool UnitFormat::compressed() const {
    return format_id != kAudioFormatLinearPCM;
}

// See audio_bridge.h. IOS32_UNIT_FORMAT_SYNC=0 asks no unit: a channel then
// has the last format the guest set on anything, 16-bit interleaved stereo
// where it set none, as it had before a unit was ever asked.
bool unitFormatSyncOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_UNIT_FORMAT_SYNC");
        return !(v && *v == '0');
    }();
    return on;
}

// See audio_bridge.h. IOS32_ERA_AU_FORMAT=0 gives no guest the format, =1
// gives it to every guest, and unset the guest's SDK decides.
bool eraUnitFormatOn() {
    static const int asked = [] {
        const char* v = getenv("IOS32_ERA_AU_FORMAT");
        return v && *v ? (*v == '0' ? 0 : 1) : -1;
    }();
    return asked < 0 ? guestCanonicalUnitEra() : asked != 0;
}

// See audio_bridge.h. IOS32_UNIT_SESSION_RATE=0 gives no unit the rate: input
// 0 keeps the rate the host's unit came with, as before the guest's session
// had a rate of its own.
bool unitSessionRateOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_UNIT_SESSION_RATE");
        return !(v && *v == '0');
    }();
    return on;
}

// An output unit ('auou') that meets the hardware: any but the generic one
// ('genr'), which is rendered by its caller and has no hardware's rate to
// follow.
bool outputUnitMeetsHardware(void* unit) {
    if (!unit) return false;
    AudioComponentDescription desc = {};
    AudioComponent comp = AudioComponentInstanceGetComponent(static_cast<AudioUnit>(unit));
    return comp && AudioComponentGetDescription(comp, &desc) == noErr &&
           desc.componentType == kAudioUnitType_Output &&
           desc.componentSubType != kAudioUnitSubType_GenericOutput;
}

bool isHardwareSide(uint32_t scope, uint32_t element) {
    return (scope == kAudioUnitScope_Output && element == 0) ||
           (scope == kAudioUnitScope_Input && element == 1);
}

// The rate of the guest's session, put on input 0 of an output unit, the
// rest of the format as the unit has it.
//
// An iPhone 5 on iOS 9.0.2 makes a RemoteIO unit with rate 0 on every side
// of both its buses -- Float32, a buffer per channel, two channels of 32
// bits, the layout today's units come with -- while 'chsr' says 44100
// (tools/devprobe, fw.audiohw.RemoteIO.defaults and
// fw.audiohw.AudioSessionGetProperty.CurrentHardwareSampleRate;
// tests/data/device_remoteio_iphone5_ios9.txt), and it keeps a rate of 0 the
// guest sets (fw.audiofiles.format.lpcm.s16.rate0.1). What rate such a
// unit takes the guest's samples at was not measured; with none of its own
// to convert from, it can only be the hardware's, which is the one 'chsr'
// says. Today's unit comes with the host's own rate on its input instead --
// 48000 on a phone, a Mac's own -- and takes the guest's samples at that.
// So the guest's unit is given its session's rate, which the unit and
// 'chsr' then say alike, rather than the device's 0, which a guest that
// reads the format and makes its sound at the rate in it would take for
// none; the host's unit converts from it. Only an output unit that meets
// the hardware (outputUnitMeetsHardware).
bool giveUnitSessionRate(void* unit_p, double rate, int* status) {
    if (status) *status = 0;
    if (!(rate > 0) || !outputUnitMeetsHardware(unit_p)) return false;
    AudioUnit unit = static_cast<AudioUnit>(unit_p);
    AudioStreamBasicDescription f = {};
    UInt32 size = sizeof f;
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Input, 0, &f, &size);
    if (st == noErr && f.mSampleRate != rate) {
        f.mSampleRate = rate;
        st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                  0, &f, sizeof f);
    }
    if (status) *status = static_cast<int>(st);
    return st == noErr;
}

// The stream format an iPhone OS 2 system's output unit came with, put on
// input 0 of one of today's: kAudioFormatFlagsAudioUnitCanonical as that
// system's header had it -- signed, packed, not interleaved, 24 fraction bits
// -- in two channels of 32 bits, at the rate input 0 has: the guest
// session's, given first (giveUnitSessionRate), or under
// IOS32_UNIT_SESSION_RATE=0 the one the unit came with.
// Only an output unit ('auou'); false, with a status where the unit refused,
// for anything else.
bool giveUnitEraFormat(void* unit_p, int* status) {
    if (status) *status = 0;
    if (!unit_p) return false;
    AudioUnit unit = static_cast<AudioUnit>(unit_p);
    AudioComponentDescription desc = {};
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    if (!comp || AudioComponentGetDescription(comp, &desc) != noErr ||
        desc.componentType != kAudioUnitType_Output) {
        return false;
    }
    AudioStreamBasicDescription f = {};
    UInt32 size = sizeof f;
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Input, 0, &f, &size);
    if (st == noErr) {
        if (!(f.mSampleRate > 0)) f.mSampleRate = 44100.0;
        f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = kEraUnitFormatFlags;
        f.mBytesPerPacket = 4;
        f.mFramesPerPacket = 1;
        f.mBytesPerFrame = 4;
        f.mChannelsPerFrame = 2;
        f.mBitsPerChannel = 32;
        f.mReserved = 0;
        st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                  0, &f, sizeof f);
    }
    if (status) *status = static_cast<int>(st);
    return st == noErr;
}

// The properties of an audio file that are not data but one reference to a
// CoreFoundation object, copied for the caller: the tags as a dictionary, the
// artwork as a data.
bool audioFilePropertyIsReference(uint32_t property) {
    return property == kAudioFilePropertyInfoDictionary ||
           property == kAudioFilePropertyAlbumArtwork;
}

// The same of what is asked without a file. Each of these answers with one
// string, array or dictionary, copied for the caller.
bool audioFileGlobalInfoIsReference(uint32_t property) {
    switch (property) {
        case kAudioFileGlobalInfo_FileTypeName:
        case kAudioFileGlobalInfo_AllExtensions:
        case kAudioFileGlobalInfo_AllUTIs:
        case kAudioFileGlobalInfo_AllMIMETypes:
        case kAudioFileGlobalInfo_ExtensionsForType:
        case kAudioFileGlobalInfo_UTIsForType:
        case kAudioFileGlobalInfo_MIMETypesForType:
            return true;
        default:
            return false;
    }
}

bool audioFormatPropertyIsReference(uint32_t property) {
    switch (property) {
        case kAudioFormatProperty_FormatName:
        case kAudioFormatProperty_ChannelLayoutName:
        case kAudioFormatProperty_ChannelLayoutSimpleName:
        case kAudioFormatProperty_ChannelName:
        case kAudioFormatProperty_ChannelShortName:
        case kAudioFormatProperty_ID3TagToDictionary:
            return true;
        default:
            return false;
    }
}

// And the ones asked *with* a reference: the specifier is a CFStringRef, four
// bytes of handle in the guest.
bool audioFileGlobalInfoSpecifierIsReference(uint32_t property) {
    return property == kAudioFileGlobalInfo_TypesForExtension ||
           property == kAudioFileGlobalInfo_TypesForUTI ||
           property == kAudioFileGlobalInfo_TypesForMIMEType;
}

// The properties of an audio file and of a file stream -- the two share the
// codes -- whose data the guest lays out otherwise, though each member is at
// the same offset on both sides: a frame's packet and a packet's frame, an
// AudioFramePacketTranslation of two SInt64 and a UInt32 that is twenty
// bytes to the guest, whose long long is aligned to four, and twenty-four
// here; and the list of formats, AudioFormatListItems of an
// AudioStreamBasicDescription and a channel layout tag, forty-four bytes each
// to the guest and forty-eight here. A byte's packet and a packet's byte are
// an AudioBytePacketTranslation, which has a UInt32 of flags after the offset
// and is twenty-four bytes on both sides, as is every other property's data
// but a reference's (audioFilePropertyIsReference).
bool audioPropertyItemWidths(uint32_t property, uint32_t* guest, uint32_t* host) {
    switch (property) {
        case kAudioFilePropertyPacketToFrame:
        case kAudioFilePropertyFrameToPacket:
            *guest = 20;
            *host = sizeof(AudioFramePacketTranslation);
            return true;
        case kAudioFilePropertyFormatList:
            *guest = 44;
            *host = sizeof(AudioFormatListItem);
            return true;
        default:
            return false;
    }
}

// The guest's items into this side's, or this side's into the guest's: as
// many whole items as both have room for, each the guest's width of its
// bytes, the rest of a wider item left zero. Answers how many.
uint32_t audioPropertyItemsCopy(const uint8_t* from, uint32_t from_size, uint32_t from_width,
                                uint8_t* to, uint32_t to_size, uint32_t to_width) {
    const uint32_t n = std::min(from_size / from_width, to_size / to_width);
    const uint32_t each = std::min(from_width, to_width);
    for (uint32_t i = 0; i < n; ++i) {
        memset(to + i * to_width, 0, to_width);
        memcpy(to + i * to_width, from + i * from_width, each);
    }
    return n;
}

// A property that is a reference, for a caller whose pointers are four bytes.
//
// CoreAudio compares the size it is handed with its own for the property and
// answers kAudioFileBadPropertySizeError ('!siz') for any other. The guest's
// honest sizeof(CFDictionaryRef) is four, this side's is eight, and the
// guest's size went to the framework as it came: a player that reads a
// song's title and artist with AudioFileGetProperty(file,
// kAudioFilePropertyInfoDictionary, &size, &dictionary) and asserts the
// answer was refused there. The framework is asked at its own width and the
// caller's size is held to the caller's own pointer, which is what a device's
// framework held it to.
//
// What comes back follows the Copy rule: the reference in `*ref` is the
// caller's. The bridge hands the guest a handle for it and writes the
// ownership down; see _AudioFileGetProperty.
int audioReferenceAtGuestWidth(uint32_t asked,
                               const std::function<int(uint32_t* size, void* data)>& get,
                               const void** ref) {
    *ref = nullptr;
    if (asked != 4) return kAudioFileBadPropertySizeError;
    const void* wide = nullptr;
    uint32_t size = sizeof wide;
    const int st = get(&size, &wide);
    if (st == noErr) *ref = wide;
    return st;
}

}  // namespace ios32

#if !TARGET_OS_IPHONE

namespace ios32 {
bool AudioBridge::call(const std::string&, Interpreter&, GuestMemory&, ObjCBridge&,
                       GuestHeap&,
                       std::string*) {
    return false;
}
uint32_t AudioBridge::token(void*) { return 0; }
void* AudioBridge::handle(uint32_t) const { return nullptr; }
// The frame loop drives audio unconditionally; off-device there is no audio
// unit to drive, and a host that refuses to link over it is no use for the
// analysis it exists to do.
void AudioBridge::pumpRender(ObjCBridge&, GuestMemory&, GuestHeap&) {}
// And with no audio unit there is never a played buffer waiting to be handed
// back, so the idle pump has no reason to try harder for the turn off-device.
bool AudioBridge::queuesWantService() { return false; }
AudioBridge::RenderStats AudioBridge::renderStats() const { return {}; }
std::vector<std::string> AudioBridge::rateInputReport() const { return {}; }
void AudioBridge::stop() {}
// Nothing here sets a category, and there is no session to ask: the one a
// session starts in, SoloAmbient.
uint32_t AudioBridge::guestSessionCategory() const { return 'solo'; }
}  // namespace ios32

#else

#include <AVFoundation/AVFoundation.h>
#include <AudioToolbox/AudioToolbox.h>
#include <set>

namespace ios32 {

namespace {

// AudioSession property and category constants. The header that declared these
// was removed after iOS 7, so the four-character codes are spelled out.
constexpr uint32_t kProp_AudioCategory = 'acat';
constexpr uint32_t kProp_OverrideCategoryMixWithOthers = 'cmix';
constexpr uint32_t kCat_AmbientSound = 'ambi';
constexpr uint32_t kCat_SoloAmbientSound = 'solo';
constexpr uint32_t kCat_MediaPlayback = 'medi';
constexpr uint32_t kCat_RecordAudio = 'reca';
constexpr uint32_t kCat_PlayAndRecord = 'plar';

// kAudioSessionNotInitialized and kAudioSessionBadPropertySizeError. What
// a read is refused with, '!ini' and kAudioSessionUnsupportedPropertyError's
// 'pty?', is AudioBridge::sessionRefusal's, in the half built for both.
constexpr uint32_t kSession_NotInitialized = '!ini';
constexpr uint32_t kSession_BadPropertySize = '!siz';

// The C API's name for the category AVAudioSession is in: what
// AudioSessionGetProperty('acat') answers. SoloAmbient, the default, is
// 'solo' on the device.
uint32_t sessionCategoryCode(NSString* category) {
    if ([category isEqualToString:AVAudioSessionCategoryAmbient]) return kCat_AmbientSound;
    if ([category isEqualToString:AVAudioSessionCategoryPlayback]) return kCat_MediaPlayback;
    if ([category isEqualToString:AVAudioSessionCategoryRecord]) return kCat_RecordAudio;
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) return kCat_PlayAndRecord;
    return kCat_SoloAmbientSound;
}

// And the mode's ('mode'): kAudioSessionMode_Default is 'dflt', as the
// device answers it; a mode the C API never had a name for reads as the
// default.
uint32_t sessionModeCode(NSString* mode) {
    if ([mode isEqualToString:AVAudioSessionModeVoiceChat]) return 'vcct';
    if ([mode isEqualToString:AVAudioSessionModeVideoRecording]) return 'vrcd';
    if ([mode isEqualToString:AVAudioSessionModeMeasurement]) return 'msmt';
    if ([mode isEqualToString:AVAudioSessionModeGameChat]) return 'gmct';
    return 'dflt';
}

// Whether the file a URL names starts as an Ogg file does; see
// audioBytesAreOgg.
bool urlNamesOgg(CFURLRef url) {
    char path[1024];
    if (!url || !CFURLGetFileSystemRepresentation(url, true, reinterpret_cast<UInt8*>(path), sizeof path))
        return false;
    FILE* fp = fopen(path, "rb");
    if (!fp) return false;
    uint8_t head[4];
    const size_t n = fread(head, 1, sizeof head, fp);
    fclose(fp);
    return audioBytesAreOgg(head, n);
}

class Args {
public:
    Args(CpuState& cpu, GuestMemory& memory) : cpu_(cpu), memory_(memory) {}
    uint32_t u() {
        if (core_ < 4) return cpu_.r[core_++];
        uint32_t v = memory_.read<uint32_t>(cpu_.sp() + stack_);
        stack_ += 4;
        return v;
    }
    int32_t i() { return static_cast<int32_t>(u()); }
    // Two ordinary words, in the two places the next two words would go.
    // Generic AAPCS rounds up to an even register pair and pads the stack to
    // eight because a 64-bit type is eight-byte aligned there; iOS aligns it to
    // four, so nothing is skipped and a value that reaches the end of the core
    // registers is split between r3 and the stack. The guest's own calls say
    // so plainly: a two-double message send puts the first double's low half in
    // r3 and its high half at the bottom of the stack.
    uint64_t u64() {
        uint64_t lo = u();
        return lo | (static_cast<uint64_t>(u()) << 32);
    }

private:
    CpuState& cpu_;
    GuestMemory& memory_;
    uint32_t core_ = 0, stack_ = 0;
};

// Audio the guest has already produced, waiting for CoreAudio to ask for it.
//
// The guest's render callback cannot run on CoreAudio's real-time thread: there
// is one register file and one live guest context, and re-entering it from
// there would race whatever the frame loop is doing. So the callback is run
// early, from the frame loop, and what it produces is queued here. The
// real-time side only copies bytes, which is all a real-time thread should be
// doing anyway.
// The lock the two audio queues take, which is not std::mutex.
//
// A pthread mutex on Darwin has no priority protocol: a thread that blocks on
// one waits at its own priority for whatever priority the owner happens to
// have. Both of these locks are held by the thread the guest is running on and
// waited on by CoreAudio's render thread, which is real-time -- so the whole
// arrangement is the textbook priority inversion. The guest thread takes the
// lock, the scheduler puts it aside for something ordinary, and the render
// thread misses its deadline waiting for a copy that is not happening. What
// comes out of the speaker is a gap, and it comes out occasionally, and more
// often on a slower phone.
//
// os_unfair_lock donates the waiter's priority to the owner, so the render
// thread's own urgency is what finishes the copy it is waiting for. It is not
// recursive and has no condition variable, and neither of these locks needs
// either -- every one of the twenty-eight sites is a lock_guard over a few
// statements.
//
// This is a change made from the shape of the problem rather than from a
// measurement: it cannot be measured on a Mac, where the guest thread is not
// competing with anything. What can be said is that it cannot be slower --
// os_unfair_lock is cheaper than a pthread mutex uncontended as well.
class AudioLock {
public:
    void lock() { os_unfair_lock_lock(&l_); }
    void unlock() { os_unfair_lock_unlock(&l_); }

private:
    os_unfair_lock l_ = OS_UNFAIR_LOCK_INIT;
};

struct RenderQueue {
    AudioLock mu;
    std::vector<uint8_t> buf;
    uint64_t head = 0, tail = 0;  // byte counters; tail - head is what is ready
    uint64_t produced = 0, consumed = 0, underruns = 0;

    size_t ready() const { return static_cast<size_t>(tail - head); }
    size_t room() const { return buf.size() - ready(); }

    // Both of these used to be a byte-at-a-time loop with a `% buf.size()` in
    // it, which is a 64-bit division *per byte* on a buffer whose size is not
    // a power of two. A wrap happens at most once in a copy, so the whole
    // thing is two memcpys with one division between them.
    //
    // It is worth saying where the old one was paying. pop runs on CoreAudio's
    // real-time thread and push runs on the thread the guest is on, and both
    // hold `mu` while they do it -- so the cost was not only the copy, it was
    // how long the real-time thread could be made to wait for a copy it was
    // not doing. Measured on this Mac with the ring and slice this code
    // actually uses (26,460-byte ring, 4,096-byte slice): a push plus a pop
    // was **5.24 us**, and is **0.09 us**. A phone's cores are slower, so the
    // number there is larger.
    void push(const uint8_t* p, size_t n) {
        const size_t cap = buf.size();
        if (!cap || !n) return;
        // More than the ring holds would wrap over itself, and only the last
        // `cap` bytes of it could ever be read back. The old loop wrapped and
        // left exactly those behind; two memcpys of the whole thing would run
        // off the end of the buffer instead, so the head of it is dropped
        // here rather than written. Callers check room() and never reach this.
        if (n > cap) {
            p += n - cap;
            tail += n - cap;
            n = cap;
        }
        const size_t at = static_cast<size_t>(tail % cap);
        const size_t first = std::min(n, cap - at);
        memcpy(buf.data() + at, p, first);
        if (n > first) memcpy(buf.data(), p + first, n - first);
        tail += n;
    }
    size_t pop(uint8_t* p, size_t n) {
        const size_t cap = buf.size();
        if (!cap) return 0;
        size_t got = std::min(n, ready());
        // ready() cannot exceed the ring: every push is preceded by a room()
        // test that leaves space for it. Clamped anyway, because what the old
        // byte-at-a-time loop did when it was not true was copy the ring round
        // twice -- wrong, but inside the buffer -- and what a pair of memcpys
        // would do is read off the end of it.
        if (got > cap) got = cap;
        if (!got) return 0;
        const size_t at = static_cast<size_t>(head % cap);
        const size_t first = std::min(got, cap - at);
        memcpy(p, buf.data() + at, first);
        if (got > first) memcpy(p + first, buf.data(), got - first);
        head += got;
        return got;
    }
    // Made larger, keeping what is ready and its order. Under `mu`. Never
    // smaller: what is ready has to fit.
    void grow(size_t cap) {
        if (cap <= buf.size()) return;
        std::vector<uint8_t> kept(ready());
        const size_t n = kept.empty() ? 0 : pop(kept.data(), kept.size());
        buf.assign(cap, 0);
        head = tail = 0;
        push(kept.data(), n);
    }
};

}  // namespace

// One per audio unit. The guest builds two -- a mixer for the sound effects and
// a second unit for the streaming music -- and they are separate streams that
// happen to arrive through the same import. A single shared queue made them
// competitors: each callback popped whatever was at the head regardless of who
// put it there, so each unit played roughly every other fragment of the other's
// audio, and between them they drained the queue at twice real time. Hence one
// queue, one guest callback, and one set of guest scratch buffers per unit.
struct AudioBridge::RenderChannel {
    void* unit = nullptr;
    // Which of the unit's inputs this one fills. A mixer has many and a guest
    // registers a callback per input; see channelFor.
    uint32_t element = 0;
    uint32_t fn = 0;
    uint32_t ref = 0;
    // AudioUnitAddRenderNotify's proc and its refCon. Same signature as the
    // render callback and called around it rather than instead of it: once
    // before the guest fills the slice and once after, which is where
    // CoreAudio would call it. What listens is a recorder -- Kamcord's --
    // reading the samples on their way past.
    uint32_t notify_fn = 0;
    uint32_t notify_ref = 0;
    uint32_t abl = 0;        // AudioBufferList  (16 bytes)
    uint32_t ts = 0;         // AudioTimeStamp   (64 bytes)
    uint32_t flags = 0;      // AudioUnitRenderActionFlags (4 bytes)
    uint32_t pcm = 0;        // the buffer the guest fills
    uint32_t pcm_bytes = 0;
    uint32_t bytes_per_frame = 4;
    uint32_t channels = 2;
    // kAudioFormatFlagIsNonInterleaved: one buffer per channel, and
    // bytes_per_frame is one channel's. The ring holds frames interleaved all
    // the same; the two ends split and join them.
    bool planar = false;
    // The guest set this input's format itself, and what it set is what it
    // writes. Until it does the format is the unit's own; see
    // syncChannelFormat.
    bool guest_set_format = false;
    // Whether the unit has been asked again at the first pull.
    bool synced_at_pull = false;
    double sample_rate = 44100.0;
    double time = 0.0;
    uint64_t nonzero = 0;
    // Absolute, and wider than a sample: negating -32768 back into an int16_t
    // gives -32768 again, which then compares greater than every sample that
    // follows and leaves the loudest-sample counter reading whatever came
    // last -- typically zero, on a stream that is anything but silent.
    int32_t peak = 0;
    FILE* dump = nullptr;
    // Whether an unreadable mData has already been reported on this channel.
    // Once per channel: a callback that leaves a stale pointer leaves it every
    // slice, and the second line says nothing the first did not.
    bool said_bad_data = false;
    // Slices held at full scale for a long run; see the rail check in
    // pumpChannel.
    uint64_t railed = 0;
    // And slices the guest handed back with no sample in them at all. See the
    // silence check in pumpChannel: this is the guest's own dropout, which the
    // queue's underrun count cannot see.
    uint64_t slices = 0, silent_slices = 0;
    // Of those, the ones that interrupted audio rather than preceding it:
    // `heard` is whether this unit has ever produced a sample, `silent_run` the
    // stretch in progress, and a stretch becomes a gap when audio returns.
    bool heard = false;
    uint64_t silent_run = 0, gaps = 0, gap_slices = 0, worst_gap_ms = 0;
    // Empty slices kept out of the ring because it still held real audio. See
    // the hold-back in pumpChannel: these are the dropouts that did not happen.
    // `held_since` is when the guest first went quiet in the run in progress,
    // zeroed by every slice that reaches the ring; see kHoldGrace.
    uint64_t held = 0;
    double held_since = 0.0;
    // Blocks the guest handed back that are byte-for-byte the block in front
    // of them. See the repeat check in pumpChannel: a mixer whose decode is
    // behind plays its last block again rather than going quiet, and that is
    // heard as the music running slow with a seam at every repeat -- which
    // every counter above this line reads as a perfectly healthy stream.
    // `repeat_tail` is the last block of the slice before, kept so that a
    // repeat across the seam is seen as one.
    uint64_t repeats = 0, repeat_runs = 0;
    bool repeating = false;
    std::vector<uint8_t> repeat_tail;
    // The largest number of frames CoreAudio has asked for in one callback.
    // The hold-back below needs it: what it is protecting is that after a
    // hold the ring still has more than a single pull in it, and a pull is
    // this, not the guest's slice. Written on the audio thread and read off
    // it, so atomic; monotonic, so a late larger callback raises the floor
    // for the next hold rather than invalidating a hold already made.
    std::atomic<uint32_t> pull_frames{0};
    // The playback rate the guest set on this input of a 3D mixer
    // (k3DMixerParam_PlaybackRate): how many times real time CoreAudio will
    // pull it. Known before the first pull, which pull_frames is not -- and a
    // short sound at a high rate is over in two or three pulls. See the fill
    // in pumpChannel.
    std::atomic<float> playback_rate{1.0f};
    RenderQueue q;
    // When a notify-only channel was last raised, in steady-clock seconds;
    // see pumpNotifyOnly.
    double notify_clock = 0.0;
    // The input's format is not linear PCM; see pumpChannel.
    bool compressed = false;
    // What makes samples of the packets the guest feeds such an input, where
    // its unit takes samples alone. bytes_per_frame and the ring are the
    // samples'.
    std::unique_ptr<PacketDecoder> packets;
    // The guest threads the last slice's callback woke with a semaphore
    // post, when it was asked for, and the counts: the next slice waits for
    // those threads to be in a wait again, or for a slice's length to go by.
    // See the settle in pumpChannel and ObjCBridge::settleBeforeSlice.
    ObjCBridge::RenderSettle settle;
};

namespace {

// The guest's frames, counted and timed like any others and then kept from
// the speaker; see audio_mute.h.
void silenceIfMuted(AudioBufferList* data, AudioUnitRenderActionFlags* flags) {
    if (!ios32::guestAudioMuted() || !data) return;
    for (UInt32 i = 0; i < data->mNumberBuffers; ++i) {
        AudioBuffer& b = data->mBuffers[i];
        if (b.mData) memset(b.mData, 0, b.mDataByteSize);
    }
    if (flags) *flags |= kAudioUnitRenderAction_OutputIsSilence;
}

// The bus number comes before the frame count in an AURenderCallback, and
// reading the fourth argument as the frame count is why every one of these
// reported "asked for 0 frames" -- element 0 -- while asking for 1024. The
// mistake only reached the audio through the fallback size below, which a
// buffer list with a byte count set never takes.
OSStatus queuedRender(void* refcon, AudioUnitRenderActionFlags* flags,
                      const AudioTimeStamp*,
                      UInt32, UInt32 frames, AudioBufferList* data) {
    auto* ch = static_cast<AudioBridge::RenderChannel*>(refcon);
    if (!ch) return noErr;
    RenderQueue& queue = ch->q;
    // Leaving a null mData in place is not "no audio", it is a malformed buffer
    // list, and AudioToolbox answers that by trapping the whole process --
    // CrashIfClientProvidedBogusAudioBufferList, which is exactly what it says.
    // A callback that supplies no memory has to supply memory.
    static thread_local std::vector<uint8_t> scratch;
    if (!data) return noErr;

    static int reports = 0;
    if (reports < 4) {
        ++reports;
        NSLog(@"ios32: CoreAudio asked for %u frames, %u buffer(s), "
              @"%u ch, %u bytes each",
              frames, data->mNumberBuffers,
              data->mBuffers[0].mNumberChannels, data->mBuffers[0].mDataByteSize);
    }
    // See RenderChannel::pull_frames.
    for (uint32_t seen = ch->pull_frames.load(std::memory_order_relaxed);
         frames > seen &&
         !ch->pull_frames.compare_exchange_weak(seen, frames,
                                                std::memory_order_relaxed);) {
    }
    // A non-interleaved format: the ring holds whole frames, and each of the
    // host's buffers is one channel of them. See RenderChannel::planar.
    if (ch->planar && data->mNumberBuffers > 1 && data->mNumberBuffers <= 8) {
        const UInt32 nb = data->mNumberBuffers;
        const size_t bps = ch->bytes_per_frame ? ch->bytes_per_frame : 4;
        const size_t need = static_cast<size_t>(frames) * bps * nb;
        static thread_local std::vector<uint8_t> frames_buf;
        static thread_local std::vector<uint8_t> planes[8];
        if (frames_buf.size() < need) frames_buf.assign(need, 0);
        size_t got = 0;
        {
            std::lock_guard<AudioLock> lock(queue.mu);
            got = queue.buf.empty() ? 0 : queue.pop(frames_buf.data(), need);
            if (got < need) ++queue.underruns;
            queue.consumed += got;
        }
        if (got < need) memset(frames_buf.data() + got, 0, need - got);
        for (UInt32 c = 0; c < nb; ++c) {
            AudioBuffer& b = data->mBuffers[c];
            const size_t plane = static_cast<size_t>(frames) * bps;
            if (!b.mData) {
                if (planes[c].size() < plane) planes[c].assign(plane, 0);
                b.mData = planes[c].data();
            }
            b.mDataByteSize = static_cast<UInt32>(plane);
            uint8_t* out = static_cast<uint8_t*>(b.mData);
            for (UInt32 f = 0; f < frames; ++f)
                memcpy(out + f * bps, frames_buf.data() + (static_cast<size_t>(f) * nb + c) * bps,
                       bps);
        }
        if (flags && got == 0) *flags |= kAudioUnitRenderAction_OutputIsSilence;
        silenceIfMuted(data, flags);
        return noErr;
    }
    bool silent = true;
    std::lock_guard<AudioLock> lock(queue.mu);
    for (UInt32 i = 0; i < data->mNumberBuffers; ++i) {
        AudioBuffer& b = data->mBuffers[i];
        UInt32 channels = b.mNumberChannels ? b.mNumberChannels : 2;
        size_t need = b.mDataByteSize ? b.mDataByteSize : frames * 2 * channels;
        if (!b.mData) {
            // Allocating on the audio thread is not something to be proud of,
            // but it settles after the first callback and the alternative is a
            // trap.
            if (scratch.size() < need) scratch.assign(need, 0);
            b.mData = scratch.data();
            b.mDataByteSize = static_cast<UInt32>(need);
        }
        uint8_t* out = static_cast<uint8_t*>(b.mData);
        size_t got = queue.buf.empty() ? 0 : queue.pop(out, need);
        if (got) silent = false;
        if (got < need) {
            // Cutting a waveform off mid-cycle is a step change, and a step
            // change is a click. At ten dropouts a second that is a harsh tone
            // sitting on top of the music rather than a gap in it, so the last
            // few samples delivered are ramped down to zero first.
            const size_t ramp = 128 * 2;  // samples, both channels
            if (got >= ramp * 2) {
                int16_t* s16 = reinterpret_cast<int16_t*>(out);
                size_t total = got / 2;
                for (size_t k = 0; k < ramp; ++k) {
                    size_t idx = total - ramp + k;
                    double g = 1.0 - static_cast<double>(k) / ramp;
                    s16[idx] = static_cast<int16_t>(s16[idx] * g);
                }
            }
            memset(out + got, 0, need - got);
            ++queue.underruns;
        }
        queue.consumed += got;
    }
    if (flags && silent) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    silenceIfMuted(data, flags);
    return noErr;
}

}  // namespace

// The descriptions CoreAudio's converter cannot take in one piece; see
// _AudioQueueEnqueueBuffer.
constexpr size_t kStuckDescBytesAbove = 16384 - 512;
constexpr size_t kStuckDescBytesUpTo = 16384 - 256;

// An AudioQueue the guest opened, and the real one carrying it.
//
// The guest owns its AudioQueueBuffers: it is handed one back when it has
// played, fills it from the file and enqueues it again, and it keeps the
// address across all of that. So each buffer exists twice -- a 28-byte struct
// and a data block inside the guest window, which is what the guest sees and
// writes, and a real AudioQueueBuffer that receives a copy at the moment of
// enqueue and is what actually reaches the speaker.
struct AudioBridge::GuestQueue {
    AudioQueueRef host = nullptr;
    AudioStreamBasicDescription format{};
    uint32_t callback = 0;  // guest AudioQueueOutputCallback
    uint32_t user = 0;      // and the refCon it wants back
    uint32_t listener = 0;  // guest AudioQueuePropertyListenerProc
    uint32_t listener_user = 0;

    struct Buffer {
        AudioQueueBufferRef host = nullptr;
        uint32_t guest = 0;     // the 28-byte AudioQueueBuffer
        uint32_t data = 0;      // the samples, in guest memory
        uint32_t capacity = 0;
        uint32_t descs = 0;     // packet descriptions the host copy can hold
        // The guest copy's room for descriptions and where they are, as this
        // side allocated them. See _AudioQueueEnqueueBuffer.
        uint32_t own_room = 0, own_at = 0;
        uint32_t in_flight = 0;  // bytes handed to CoreAudio, owed back
        // The first half of an enqueue the queue is given as two; see
        // _AudioQueueEnqueueBuffer. Its completion is not the guest's.
        AudioQueueBufferRef head = nullptr;
    };
    std::vector<Buffer> buffers;

    // CoreAudio's thread only appends here; pumpQueues drains it where guest
    // code can run.
    AudioLock mu;
    std::vector<uint32_t> finished;   // guest buffer addresses to refill
    std::vector<uint32_t> changed;    // property ids that fired
    uint64_t enqueued = 0, played = 0, nonzero = 0;
    int32_t peak = 0;
    // Set by AudioQueueSetOfflineRenderFormat: this queue is a decoder rather
    // than a voice, and nothing it produces is meant to be heard directly.
    // Kept because it is what the samples it hands back are in -- see measure.
    AudioStreamBasicDescription offline{};
    uint64_t offline_renders = 0, offline_bytes = 0;
    // Offline renders in a row that produced nothing, and whether the guest
    // flushed the queue since it last enqueued. A decoder asked again and
    // again for samples it has none of is a guest loop that does not end --
    // a guest's audio thread can make six hundred thousand such calls a second,
    // holding a lock its main thread then wants -- and whether the input had
    // run out is the first thing to know about it. See _AudioQueueOfflineRender.
    uint64_t empty_run = 0;
    bool flushed = false;
    // How the far end of that hand-back went. A finished buffer the guest is
    // never told about is a track that stops, and the three ways it can go
    // missing -- nobody drained the list, the callback was gone, the call into
    // the guest failed -- look identical from the speaker. Counted separately
    // so one run says which.
    uint64_t delivered = 0, orphaned = 0;
    // A recording queue, made by AudioQueueNewInput: the buffers go the other
    // way. CoreAudio fills a host buffer and its thread notes it here with
    // the time it was captured at; pumpQueues copies the samples into the
    // guest's buffer and calls the input callback with them, the timestamp
    // in `stamp_at` -- a guest AudioTimeStamp, which is laid out as the host's.
    bool input = false;
    struct Captured {
        uint32_t gbuf = 0;
        AudioTimeStamp time{};
        uint32_t ndescs = 0;
    };
    std::vector<Captured> captured;
    uint32_t stamp_at = 0;
};

namespace {

// mu-law is what a 1988 .au file holds, and the loudness of a stream in it is
// not visible in the bytes: the code for silence is 0xff, not zero. Decoding is
// the only way to say anything true about what the guest handed over.
int16_t ulawToLinear(uint8_t u) {
    u = ~u;
    int t = ((u & 0x0f) << 3) + 0x84;
    t <<= (u & 0x70) >> 4;
    t -= 0x84;
    return static_cast<int16_t>((u & 0x80) ? -t : t);
}

// `fmt` rather than q.format, because an offline queue has two: it is created
// over the compressed stream and produces the PCM it was later told to. Reading
// the samples it hands back as MP3 bytes makes `peak` a count of set bits.
void measure(AudioBridge::GuestQueue& q, const AudioStreamBasicDescription& fmt,
             const uint8_t* p, size_t n) {
    const bool ulaw = fmt.mFormatID == kAudioFormatULaw;
    const bool pcm16 = fmt.mFormatID == kAudioFormatLinearPCM &&
                       fmt.mBitsPerChannel == 16;
    for (size_t i = 0; i < n; ++i) {
        int32_t v;
        if (ulaw) {
            v = ulawToLinear(p[i]);
        } else if (pcm16) {
            if (i + 1 >= n) break;
            int16_t s;
            memcpy(&s, p + i, 2);
            v = s;
            ++i;
        } else {
            v = p[i] ? 1 : 0;
        }
        if (v < 0) v = -v;
        if (v) ++q.nonzero;
        if (v > q.peak) q.peak = v;
    }
}

// The offline render this thread is inside of, if it is inside one.
//
// A queue that renders offline gives its buffers back from inside
// AudioQueueOfflineRender, on the thread that called it, whatever run loop it
// was made with, and never outside: an iPhone 5 on iOS 9 and today's framework
// say the same (tools/devprobe's fw.audioqueue.offline). So the guest's callback is
// made there and then, as an AudioFile's read proc is, and nothing is left for
// pumpQueues. A buffer of the stream's last render that waited for the pump
// came back after the guest had closed the file its callback reads from.
struct OfflineRender {
    AudioBridge::GuestQueue* queue;
    ObjCBridge* objc;
    GuestMemory* memory;
    uint32_t queue_token;  // the guest's word for the queue
};
thread_local const OfflineRender* g_offline_render = nullptr;

struct OfflineRenderGuard {
    explicit OfflineRenderGuard(const OfflineRender* r) : outer(g_offline_render) { g_offline_render = r; }
    ~OfflineRenderGuard() { g_offline_render = outer; }
    const OfflineRender* outer;
};

void giveBackInRender(const OfflineRender& r, uint32_t gbuf) {
    AudioBridge::GuestQueue* q = r.queue;
    if (!q->callback) {
        std::lock_guard<AudioLock> lock(q->mu);
        ++q->orphaned;
        return;
    }
    r.memory->write<uint32_t>(gbuf + 8, 0);
    uint64_t rv = 0;
    std::string why;
    if (!r.objc->callGuestPointer(q->callback, {q->user, r.queue_token, gbuf}, {}, &rv, &why)) {
        NSLog(@"ios32: AudioQueue offline callback failed: %s", why.c_str());
        q->callback = 0;
        return;
    }
    std::lock_guard<AudioLock> lock(q->mu);
    ++q->delivered;
}

void queueBufferDone(void* user, AudioQueueRef, AudioQueueBufferRef buf) {
    auto* q = static_cast<AudioBridge::GuestQueue*>(user);
    if (!q) return;
    std::unique_lock<AudioLock> lock(q->mu);
    for (auto& b : q->buffers) {
        if (b.head && b.head == buf) return;
        if (b.host != buf) continue;
        q->played += b.in_flight;
        b.in_flight = 0;
        const uint32_t guest = b.guest;
        const OfflineRender* r = g_offline_render;
        if (!r || r->queue != q) {
            q->finished.push_back(guest);
            return;
        }
        // The guest enqueues from its callback, which takes this lock.
        lock.unlock();
        giveBackInRender(*r, guest);
        return;
    }
    // A queue being disposed of gives back every buffer it still holds, and
    // its record let go of them before the dispose: see _AudioQueueDispose.
    if (!q->host) return;
    // A completion for a buffer this queue does not know. Said because the
    // silence it makes is indistinguishable from a completion that never
    // arrived, and the two have nothing in common: one is a lost buffer and
    // the other is a queue that never consumed one.
    static uint32_t said = 0;
    if (++said <= 8)
        NSLog(@"ios32: a queue finished with a buffer it was not given: %p", (void*)buf);
}

// The recording side's completion: a host buffer full of captured audio. Only
// noted here -- the copy into guest memory and the call into the guest are
// pumpQueues', on a thread guest code may run on.
void queueInputDone(void* user, AudioQueueRef, AudioQueueBufferRef buf,
                    const AudioTimeStamp* when, UInt32 ndescs,
                    const AudioStreamPacketDescription*) {
    auto* q = static_cast<AudioBridge::GuestQueue*>(user);
    if (!q) return;
    std::lock_guard<AudioLock> lock(q->mu);
    for (auto& b : q->buffers) {
        if (b.host != buf) continue;
        AudioBridge::GuestQueue::Captured c;
        c.gbuf = b.guest;
        if (when) c.time = *when;
        c.ndescs = ndescs;
        q->captured.push_back(c);
        return;
    }
}

void queuePropertyChanged(void* user, AudioQueueRef, AudioQueuePropertyID id) {
    auto* q = static_cast<AudioBridge::GuestQueue*>(user);
    if (!q) return;
    std::lock_guard<AudioLock> lock(q->mu);
    q->changed.push_back(id);
}

}  // namespace

// A file the guest reads for itself, with AudioToolbox doing nothing but the
// parsing. A guest that keeps its audio inside an archive opens it this way:
// the bytes are already in guest memory, there is no file on disk to name, and
// it hands AudioFile a reader over that block.
//
// The bridge, the memory and the heap are noted here at open time because the
// procs below are reached from CoreAudio with nothing else: an
// AudioFile_ReadProc's only context is its inClientData. Keeping them is safe
// because all three outlive this bridge -- the ObjCBridge owns it, and the
// memory and the heap are its own members.
struct AudioBridge::GuestFile {
    AudioFileID host = nullptr;
    // The token the guest holds, kept so that AudioFileClose can find the
    // record without going through the handle table. A stopped session has
    // already closed the file and forgotten the pointer, but the table has not:
    // see stop(), and _AudioFileClose for what it would otherwise close twice.
    uint32_t tok = 0;
    ObjCBridge* objc = nullptr;
    GuestMemory* memory = nullptr;
    GuestHeap* heap = nullptr;

    // The guest's four procs and the client data it wants handed back. Kept as
    // the words the guest passed: they are only ever branched to, never read.
    uint32_t read_fn = 0, write_fn = 0, size_fn = 0, set_size_fn = 0;
    uint32_t client = 0;

    // Guest memory the procs need and CoreAudio cannot provide. A read proc is
    // handed a host buffer and a host UInt32*, and the guest can write to
    // neither; these are what it is given instead. Grown on demand and freed by
    // AudioFileClose.
    uint32_t scratch = 0, scratch_bytes = 0;
    uint32_t actual = 0;  // the UInt32 the proc stores its byte count into

    // What the guest last said the file was, for the log line at open.
    uint64_t size = 0;
    // The whole file, read through the guest's proc once, front to back, at
    // the open; every read after that is answered from here. See
    // readWholeGuestFile. Empty for a file that was not read that way.
    std::vector<uint8_t> whole;
    bool whole_read = false;
    // A proc that has already failed once. Every later call is refused rather
    // than retried: what makes one fail is the guest being gone or stopped, and
    // AudioFile answers a read error by giving up on the file, which is the
    // outcome wanted anyway.
    bool broken = false;
};

// A file the guest has not got: bytes arrive over the network and are handed to
// AudioToolbox as they come, which answers with the format when it has worked
// it out and then with packets. A streaming music player does nothing else.
//
// The other five calls of the family were generated and none of them could be
// reached: AudioFileStreamOpen is the only one that takes a function pointer,
// which the generator refuses on principle -- it cannot invent a thunk -- and
// without the open there is no stream to parse into. So the gap was one call
// wide and six calls deep.
//
// The two procs are synchronous, like AudioFile's and unlike everything else
// in this file: AudioFileStream has no thread. It calls back from inside
// AudioFileStreamParseBytes, on the thread that called it, which is the thread
// that already owns the guest. See guestFileRead for the argument in full.
struct AudioBridge::GuestFileStream {
    AudioFileStreamID host = nullptr;
    // Found by token rather than by the pointer the token names, for the
    // reason _AudioFileClose gives: a stopped session has already closed the
    // stream and the handle table still holds what was closed.
    uint32_t tok = 0;
    ObjCBridge* objc = nullptr;
    GuestMemory* memory = nullptr;
    GuestHeap* heap = nullptr;

    // The guest's two procs and the client data handed back to them. Kept as
    // the words the guest passed: they are only ever branched to.
    uint32_t listener_fn = 0, packets_fn = 0, client = 0;

    // Guest memory the procs need and AudioFileStream cannot provide.
    //
    // The packets proc is handed a pointer into AudioFileStream's own buffer
    // and the property proc a UInt32 it may write to; both are host addresses.
    // These are what the guest is given instead, and the bytes are copied
    // across at each call. Not a design choice -- there is no arrangement in
    // which a 32-bit guest dereferences a host address -- and it is the same
    // bounce AudioFile's read proc makes, one direction fewer.
    uint32_t data = 0, data_bytes = 0;
    uint32_t descs = 0, descs_bytes = 0;
    uint32_t flags_cell = 0;

    // A proc that has already failed once; see GuestFile::broken. There is one
    // difference: AudioFileStream has no way to be told, so what a broken
    // stream does is stop calling the guest and keep parsing.
    bool broken = false;
};

namespace {

// Raised while one of the procs below has guest code on this thread's stack.
//
// What it keeps out is the audio pump. ObjCBridge::callGuest runs pumpRender at
// the end of the *outermost* guest call, the pump hands the guest an AudioQueue
// buffer to refill, and refilling one is exactly what a guest can do by calling
// AudioFileReadPackets -- which would be a second AudioFile call, on the same
// file, from inside the first one's read proc. AudioToolbox does not expect
// that of a client, and whatever it does about it happens several frames below
// anything that could name the guest that caused it.
//
// Per thread and not per file: the file the pump would re-enter need not be the
// one being read, and a skipped pump costs one frame of lookahead -- the next
// callback to return runs it.
thread_local int g_in_file_proc = 0;

struct FileProcGuard {
    FileProcGuard() { ++g_in_file_proc; }
    ~FileProcGuard() { --g_in_file_proc; }
};

// Guest memory to bounce a transfer through, at least `want` bytes of it.
//
// Rounded up to a power of two above 4 KB because the request sizes come in
// steps -- AudioFile sniffs a header in tens of bytes and then reads packets in
// tens of kilobytes -- and allocating for each one separately would churn the
// guest's own heap underneath it for nothing.
uint32_t fileScratch(AudioBridge::GuestFile* f, uint32_t want) {
    if (f->scratch && f->scratch_bytes >= want) return f->scratch;
    // Not a policy, a bound: the doubling below has to terminate, and a read
    // this size is a corrupt length rather than a song.
    if (want > (64u << 20)) return 0;
    uint32_t size = 4096;
    while (size < want) size *= 2;
    uint32_t block = f->heap->alloc(size);
    if (!block) return 0;
    if (f->scratch) f->heap->free(f->scratch);
    f->scratch = block;
    f->scratch_bytes = size;
    return block;
}

// The one thing every proc here does: call the guest, and report a failure the
// same way each time. Named separately because "the guest could not be run" is
// not a read error and the log line is the only place it is ever visible.
bool runFileProc(AudioBridge::GuestFile* f, const char* what, uint32_t fn,
                 const std::vector<uint32_t>& core,
                 const std::vector<uint32_t>& stack, uint64_t* result) {
    if (!f || f->broken || !fn) return false;
    FileProcGuard guard;
    std::string why;
    if (f->objc->callGuestPointer(fn, core, stack, result, &why)) return true;
    NSLog(@"ios32: guest AudioFile %s proc failed: %s", what, why.c_str());
    f->broken = true;
    return false;
}

// Synchronous, unlike every other guest callback in this file.
//
// The AudioQueue and render callbacks are deferred to a pump because CoreAudio
// raises them on a real-time thread of its own and there is one guest register
// file. AudioFile has no thread: it reads on whichever thread called
// AudioFileOpenWithCallbacks or AudioFileReadPackets, which is the thread that
// already owns the guest. So the guest is re-entered where it stands, the way
// a qsort comparator is -- see ObjCBridge::callGuest and the _qsort bridge,
// which is the pattern this follows.
//
// The argument layout is the ordinary one for this ABI and was read off a guest
// rather than assumed: its read proc spills r1 and r2 to adjacent words and
// loads them back as one 64-bit position, and reaches its buffer and its
// actualCount at the first two words of the caller's stack. No even-register
// rounding for the SInt64, which is what generic AAPCS would do; see the Args
// class above for why iOS does not.
static OSStatus guestFileReadThrough(AudioBridge::GuestFile* f, SInt64 pos, UInt32 count,
                                     void* buffer, UInt32* actual) {
    if (actual) *actual = 0;
    if (!f || !buffer) return kAudio_ParamError;
    if (count == 0) return noErr;
    const uint32_t g = fileScratch(f, count);
    if (!g) return kAudioFileUnspecifiedError;

    GuestMemory& memory = *f->memory;
    // Zeroed first: the guest's proc leaves this alone on a path it thinks is
    // an error, and a count left over from the last read would then be taken
    // for bytes it never wrote.
    memory.write<uint32_t>(f->actual, 0);
    const uint64_t upos = static_cast<uint64_t>(pos);
    uint64_t rv = 0;
    if (!runFileProc(f, "read", f->read_fn,
                     {f->client, static_cast<uint32_t>(upos),
                      static_cast<uint32_t>(upos >> 32), count},
                     {g, f->actual}, &rv)) {
        return kAudioFileUnspecifiedError;
    }

    // Clamped to what was asked for, not to what the guest claims: the count
    // comes back through guest memory, and a wild one would run the copy below
    // off the end of CoreAudio's buffer rather than off the end of ours.
    uint32_t got = memory.read<uint32_t>(f->actual);
    if (got > count) got = count;
    if (got) memcpy(buffer, memory.host(g), got);
    if (actual) *actual = got;
    return static_cast<OSStatus>(static_cast<uint32_t>(rv));
}

// The read CoreAudio is given. A file read whole at the open is answered from
// that copy; any other goes to the guest's proc as it asks.
OSStatus guestFileRead(void* client, SInt64 pos, UInt32 count, void* buffer,
                       UInt32* actual) {
    auto* f = static_cast<AudioBridge::GuestFile*>(client);
    if (f && f->whole_read) {
        if (actual) *actual = 0;
        if (!buffer || pos < 0) return kAudio_ParamError;
        const uint64_t at = static_cast<uint64_t>(pos);
        if (at >= f->whole.size() || count == 0) return noErr;
        const size_t n = std::min<size_t>(count, f->whole.size() - at);
        memcpy(buffer, f->whole.data() + at, n);
        if (actual) *actual = static_cast<UInt32>(n);
        return noErr;
    }
    return guestFileReadThrough(f, pos, count, buffer, actual);
}

// A guest's read proc of this era was written for the parser of its day,
// which read a file front to back, and some are sequential and nothing else:
// a streaming reader over a pack file with a 128 KB window that slides only
// forwards. Today's MP3 parser reads the first block, then the last 128 bytes
// for an ID3v1 tag, then goes back to the start and scans with steps back --
// and such a proc answers those with whatever its window holds. A guest's
// music was then taken for MPEG layer 1 at 32 kHz, the queue for it was
// refused, and the guest read its music into a null buffer.
//
// So a read-only file of a sensible size is read whole at the open, in order,
// through the guest's own proc, and the parser reads that copy however it
// likes. A proc that fails, or a file too big to hold, is left to be read
// through as before.
bool readWholeGuestFile(AudioBridge::GuestFile* f, uint64_t size) {
    constexpr uint64_t kWholeFileLimit = 16ull << 20;
    constexpr uint32_t kChunk = 64u << 10;
    if (!f || f->write_fn || size == 0 || size > kWholeFileLimit) return false;
    std::vector<uint8_t> whole(static_cast<size_t>(size));
    uint64_t at = 0;
    while (at < size) {
        const UInt32 want = static_cast<UInt32>(std::min<uint64_t>(kChunk, size - at));
        UInt32 got = 0;
        if (guestFileReadThrough(f, static_cast<SInt64>(at), want, whole.data() + at, &got) !=
                noErr ||
            got == 0)
            break;
        at += got;
    }
    if (at == 0) return false;
    whole.resize(static_cast<size_t>(at));
    f->whole = std::move(whole);
    f->whole_read = true;
    return true;
}

// The other direction, and the one no guest staged here takes: every one passes
// NULL for inWriteFunc. Installed anyway, because a guest that supplies one has
// asked for a writable file and refusing the proc would fail the open rather
// than the write -- an error a hundred lines away from the thing that is
// missing.
OSStatus guestFileWrite(void* client, SInt64 pos, UInt32 count,
                        const void* buffer, UInt32* actual) {
    auto* f = static_cast<AudioBridge::GuestFile*>(client);
    if (actual) *actual = 0;
    if (!f || !buffer) return kAudio_ParamError;
    if (count == 0) return noErr;
    const uint32_t g = fileScratch(f, count);
    if (!g) return kAudioFileUnspecifiedError;

    GuestMemory& memory = *f->memory;
    memcpy(memory.host(g), buffer, count);
    memory.write<uint32_t>(f->actual, 0);
    const uint64_t upos = static_cast<uint64_t>(pos);
    uint64_t rv = 0;
    if (!runFileProc(f, "write", f->write_fn,
                     {f->client, static_cast<uint32_t>(upos),
                      static_cast<uint32_t>(upos >> 32), count},
                     {g, f->actual}, &rv)) {
        return kAudioFileUnspecifiedError;
    }
    uint32_t put = memory.read<uint32_t>(f->actual);
    if (put > count) put = count;
    if (actual) *actual = put;
    return static_cast<OSStatus>(static_cast<uint32_t>(rv));
}

// Two words back, r0 and r1, which is what callGuest already assembles its
// result from. A guest's size proc can be a two-instruction load of the length
// it stored beside the pointer, so this is called once per open and again
// whenever AudioFile wants to know where the end is.
SInt64 guestFileGetSize(void* client) {
    auto* f = static_cast<AudioBridge::GuestFile*>(client);
    if (!f) return 0;
    uint64_t rv = 0;
    if (!runFileProc(f, "get-size", f->size_fn, {f->client}, {}, &rv)) return 0;
    f->size = rv;
    return static_cast<SInt64>(rv);
}

// ---- and the same two things for a stream
//
// Guest memory to bounce a transfer through, one slot per shape. Separate from
// fileScratch because a stream has two of them live at once -- the packet
// bytes and the descriptions that say where each packet starts -- and one
// growing block cannot be both.
uint32_t streamScratch(AudioBridge::GuestFileStream* f, uint32_t* block,
                       uint32_t* have, uint32_t want) {
    if (*block && *have >= want) return *block;
    // The same bound and the same reason as fileScratch: the doubling has to
    // terminate, and a packet run this size is a corrupt length.
    if (want > (64u << 20)) return 0;
    uint32_t size = 4096;
    while (size < want) size *= 2;
    uint32_t got = f->heap->alloc(size);
    if (!got) return 0;
    if (*block) f->heap->free(*block);
    *block = got;
    *have = size;
    return got;
}

bool runStreamProc(AudioBridge::GuestFileStream* f, const char* what,
                   uint32_t fn, const std::vector<uint32_t>& core,
                   const std::vector<uint32_t>& stack) {
    if (!f || f->broken || !fn) return false;
    FileProcGuard guard;
    uint64_t rv = 0;
    std::string why;
    if (f->objc->callGuestPointer(fn, core, stack, &rv, &why)) return true;
    NSLog(@"ios32: guest AudioFileStream %s proc failed: %s", what, why.c_str());
    f->broken = true;
    return false;
}

// "I have worked out something about this stream." The property is named by a
// four-character code the guest already knows and reads back with
// AudioFileStreamGetProperty, which is generated; nothing is handed over here
// but the name.
//
// Except ioFlags, which is in *and* out: the guest may set
// kAudioFileStreamPropertyFlag_CacheProperty to say it wants the value kept.
// So a guest word is written before the call and read after it, and the host's
// own flags word is only updated when the guest actually ran -- a proc that
// could not be entered has not asked for anything.
void guestStreamProperty(void* client, AudioFileStreamID stream,
                         AudioFileStreamPropertyID id,
                         AudioFileStreamPropertyFlags* ioFlags) {
    auto* f = static_cast<AudioBridge::GuestFileStream*>(client);
    if (!f) return;
    (void)stream;
    if (!f->flags_cell) return;
    f->memory->write<uint32_t>(f->flags_cell,
                            ioFlags ? static_cast<uint32_t>(*ioFlags) : 0);
    if (!runStreamProc(f, "property", f->listener_fn,
                       {f->client, f->tok, id, f->flags_cell}, {})) {
        return;
    }
    if (ioFlags) {
        *ioFlags = static_cast<AudioFileStreamPropertyFlags>(
            f->memory->read<uint32_t>(f->flags_cell));
    }
}

// "Here are some packets." The data is inside AudioFileStream's own buffer and
// the descriptions beside it, both host addresses, so both are copied into
// guest memory first and the guest is handed those.
//
// An AudioStreamPacketDescription is sixteen bytes on both sides -- an SInt64
// offset, eight-byte aligned in either ABI, and two UInt32s after it -- which
// is the same fact _AudioQueueAllocateBufferWithPacketDescriptions rests on.
//
// Five arguments: four in the core registers and the fifth on the stack, which
// is what callGuest's two lists are.
void guestStreamPackets(void* client, UInt32 nbytes, UInt32 npackets,
                        const void* data,
                        AudioStreamPacketDescription* descs) {
    auto* f = static_cast<AudioBridge::GuestFileStream*>(client);
    if (!f) return;
    uint32_t gdata = 0;
    if (nbytes && data) {
        gdata = streamScratch(f, &f->data, &f->data_bytes, nbytes);
        if (!gdata) return;
        memcpy(f->memory->host(gdata), data, nbytes);
    }
    uint32_t gdescs = 0;
    if (npackets && descs) {
        // The multiplication before the allocation, because npackets comes
        // from a parser reading bytes off a network.
        if (npackets > (1u << 20)) return;
        gdescs = streamScratch(f, &f->descs, &f->descs_bytes, npackets * 16);
        if (!gdescs) return;
        memcpy(f->memory->host(gdescs), descs, npackets * 16);
    }
    runStreamProc(f, "packets", f->packets_fn,
                  {f->client, nbytes, npackets, gdata}, {gdescs});
}

// Not exercised by anything staged either, for the same reason guestFileWrite
// is not: a read-only open never sets a size.
OSStatus guestFileSetSize(void* client, SInt64 size) {
    auto* f = static_cast<AudioBridge::GuestFile*>(client);
    if (!f) return kAudio_ParamError;
    const uint64_t usize = static_cast<uint64_t>(size);
    uint64_t rv = 0;
    if (!runFileProc(f, "set-size", f->set_size_fn,
                     {f->client, static_cast<uint32_t>(usize),
                      static_cast<uint32_t>(usize >> 32)},
                     {}, &rv)) {
        return kAudioFileUnspecifiedError;
    }
    return static_cast<OSStatus>(static_cast<uint32_t>(rv));
}

}  // namespace

// Minted out of the ObjC bridge's opaque table rather than out of a table of
// this one's own.
//
// Two tables meant two tokens for one thing: a CoreAudio object this file
// handed the guest was a 0xA0D0xxxx that the generated bridges -- which resolve
// everything through ObjCBridge::objectFor -- could not read, and one they
// handed over was a 0xE0000000 this file could not. Neither half is wrong on
// its own and the pair is unusable: a guest opens a sound with AudioFileOpenURL
// from here and reads it with AudioFileReadBytes from there.
//
// The old base is still recognised so that nothing which kept a token across
// this change is left holding one nobody answers for.
uint32_t AudioBridge::token(void* p) {
    if (!p) return 0;
    if (objc_) return objc_->opaqueHandle(p);
    for (size_t i = 0; i < handles_.size(); ++i) {
        if (handles_[i] == p) return kHandleBase + static_cast<uint32_t>(i);
    }
    handles_.push_back(p);
    return kHandleBase + static_cast<uint32_t>(handles_.size() - 1);
}

AudioBridge::GuestFileStream* AudioBridge::streamFor(uint32_t tok) {
    for (GuestFileStream* f : streams_) {
        if (f->tok == tok) return f;
    }
    return nullptr;
}

void* AudioBridge::handle(uint32_t tok) const {
    if (!tok) return nullptr;
    if (tok >= kHandleBase && tok - kHandleBase < handles_.size()) {
        return handles_[tok - kHandleBase];
    }
    if (!objc_) return nullptr;
    // An opaque token, an ordinary handle -- a generated bridge that answered
    // with one of these objects gave the guest an object handle -- or a shell,
    // which is how an Objective-C object can reach the guest instead; tokenFor
    // checks each. See the stream bridges in cg_bridge.mm, which took a shell
    // as null.
    return objc_->tokenFor(tok);
}

bool AudioBridge::call(const std::string& sym_name, Interpreter& interpreter, GuestMemory& memory,
                       ObjCBridge& objc, GuestHeap& heap, std::string* err) {
    const Sym sym(sym_name);  // see bridge_sym.h
    // Remembered so that token() and handle() can reach the one table both
    // bridges share; see token().
    objc_ = &objc;
    CpuState& cpu = interpreter.cpu();
    Args a(cpu, memory);
    // IOS32_AUDIOWATCH=1, or a substring to keep only the calls whose name
    // contains it: every CoreAudio call the guest makes, in order, with the
    // status it was answered with.
    //
    // "There is no music" is a question about a sequence, and every other line
    // in this file reports one call. A guest can open its music, make a queue
    // for it and set a render format, be answered noErr each time, and still
    // never render a frame -- and no single line says which call it stopped at.
    // Written from a destructor so that the status is the one the guest is
    // about to read, whichever of the hundred returns in this function produced
    // it.
    //
    // Only the calls this file actually answered. A symbol it does not know
    // falls through to the generated bridge, which answers it afterwards -- so
    // reporting r0 on the way out of here describes the state *before* the
    // call ran, and for an unhandled one that is the first argument still
    // sitting in the register. Every AUGraph entry point read that way as
    // "returned the graph pointer", which reads exactly like a whole API
    // nobody had bridged; all of them are bridged, and it was this line that
    // was wrong.
    struct Watch {
        const char* name;
        const CpuState& cpu;
        bool on;
        bool handled = false;
        ~Watch() {
            if (!on) return;
            if (handled) NSLog(@"ios32: audio: %s -> %#x", name, cpu.r[0]);
            else NSLog(@"ios32: audio: %s (not answered here)", name);
        }
    };
    static const char* const watch_for = getenv("IOS32_AUDIOWATCH");
    Watch watching{
        sym_name.c_str(), cpu,
        watch_for && (!strcmp(watch_for, "1") ||
                      strstr(sym_name.c_str(), watch_for) != nullptr)};
    auto ret = [&](uint32_t v) {
        cpu.r[0] = v;
        watching.handled = true;
    };
    auto ptr = [&](uint32_t g) -> void* { return g ? memory.host(g) : nullptr; };
    // A disposed queue keeps its token and its record -- the CoreAudio callback
    // may still hold the record -- but loses its host queue, and that is what
    // makes a stale token answer as a bad parameter rather than as a pointer to
    // freed CoreAudio state.
    auto queueFor = [&](uint32_t tok) -> GuestQueue* {
        void* h = handle(tok);
        for (GuestQueue* q : queues_)
            if (q->host && q->host == h) return q;
        return nullptr;
    };

#include "audio_bridge/call_services_units.mm"
#include "audio_bridge/call_units_files.mm"

#include "audio_bridge/call_queues_extfile.mm"

    return false;
}


// One per input of one unit, and the element is half the key.
//
// A multichannel mixer is a single AudioUnit with an input element per voice,
// and a guest that wants three sounds at once registers three render callbacks
// on it, one per input. Keyed by the unit alone, all three were one channel:
// each registration overwrote the last guest function, two of the three voices
// were never asked to fill anything, and one queue was handed to all three of
// the mixer's inputs.
AudioBridge::RenderChannel* AudioBridge::channelFor(void* unit, uint32_t element) {
    for (RenderChannel* c : channels_)
        if (c->unit == unit && c->element == element) return c;
    // Never freed: the real-time callback holds the pointer, and a unit the
    // guest disposed of can still have one call in flight.
    RenderChannel* c = new RenderChannel();
    c->unit = unit;
    c->element = element;
    c->bytes_per_frame = bytes_per_frame_;
    c->channels = channels_per_frame_;
    c->sample_rate = sample_rate_;
    syncChannelFormat(*c);
    // A render notify belongs to the unit and not to one of its inputs, so an
    // input registered after one was installed inherits it. Otherwise a
    // recorder that asked the mixer for its samples would hear whichever voice
    // happened to be registered first and no other.
    for (RenderChannel* o : channels_) {
        if (o->unit == unit && o->notify_fn) {
            c->notify_fn = o->notify_fn;
            c->notify_ref = o->notify_ref;
            break;
        }
    }
    // A unit has one clock, and every input of it is asked for the same
    // moment. A channel registered part way through a session used to start
    // its sample time at zero, so the first thing its callback was asked for
    // was a slice from before the graph began.
    //
    // Kamcord is where that shows. It replaces CocosDenshion's sound engine
    // with a software mixer of its own and sets an input callback on a fresh
    // mixer element for each effect it plays, so a channel appears at the
    // moment of the sound. The first one -- the one whose zero happened to be
    // the graph's zero -- was the only one that ever produced a sample; every
    // effect after it came back silence.
    for (RenderChannel* o : channels_) {
        if (o->unit == unit && o->time > c->time) c->time = o->time;
    }
    channels_.push_back(c);
    return c;
}

// The format of an input the guest set no format on is the unit's, and the
// unit is asked for it.
//
// A guest may install a render callback and never set a stream format: it
// reads the one the unit has, or was written knowing it. The channel used to
// start from the last format the guest had set on anything -- 16-bit
// interleaved stereo where it had set none -- while CoreAudio asked this side
// for what the unit really held, which on today's output unit is Float32, not
// interleaved, one buffer per channel. So the host asked for two buffers and
// the guest was handed a list of one: a callback that had read "not
// interleaved, two channels" off the unit took mBuffers[1].mData out of the
// bytes after the list and wrote its right channel through zero, and one that
// sized a stack buffer by mNumberBuffers mixed twice what it had room for.
//
// Asked when the channel is made and once more at the first pull, since a
// unit's format can move when it is initialised or connected. A format the
// guest sets on the input is the last word; see guest_set_format.
void AudioBridge::syncChannelFormat(RenderChannel& c) {
    if (c.guest_set_format || !c.unit || !unitFormatSyncOn()) return;
    UnitFormat f;
    if (!unitInputFormat(c.unit, c.element, &f)) return;
    const double rate = f.sample_rate > 0 ? f.sample_rate : c.sample_rate;
    if (c.bytes_per_frame == f.bytes_per_frame && c.channels == f.channels &&
        c.planar == f.planar() && c.compressed == f.compressed() && c.sample_rate == rate) {
        return;
    }
    c.sample_rate = rate;
    c.bytes_per_frame = f.bytes_per_frame;
    c.channels = f.channels;
    c.planar = f.planar();
    c.compressed = f.compressed();
    NSLog(@"ios32: input %u of unit %p has the unit's own format, the guest having set "
          @"none: %.0f Hz, id %#x flags %#x, %u B/frame %u ch %u bits",
          c.element, c.unit, f.sample_rate, f.format_id, f.flags, f.bytes_per_frame,
          f.channels, f.bits);
}

bool AudioBridge::hasStartingFormat(void* unit) const {
    return std::find(started_units_.begin(), started_units_.end(), unit) != started_units_.end();
}

void AudioBridge::dropStartingFormat(void* unit) {
    auto at = std::find(started_units_.begin(), started_units_.end(), unit);
    if (at != started_units_.end()) started_units_.erase(at);
}

// The format input 0 of an output unit starts with for the guest, given
// where the bridge first has the unit: when the guest makes it, or -- a
// graph's output node, which the bridge does not see made -- when a callback
// is set on that input. The guest session's rate, so that the unit and
// 'chsr' say one rate and a guest that sets no format is played at the rate
// it made its sound at (giveUnitSessionRate); and for a guest of iPhone OS 2
// that system's 8.24, at that rate (giveUnitEraFormat). Not over a format
// the guest set on that input, and once: a unit given it is followed only
// by followSessionRate.
void AudioBridge::giveStartingFormat(void* unit, const char* at) {
    const bool rate_on = unitSessionRateOn(), era_on = eraUnitFormatOn();
    if (!unit || (!rate_on && !era_on) || hasStartingFormat(unit)) return;
    RenderChannel* chan = nullptr;
    for (RenderChannel* c : channels_)
        if (c->unit == unit && c->element == 0) chan = c;
    if (chan && chan->guest_set_format) return;
    int st = 0;
    bool given = false;
    if (rate_on) {
        const double rate = guestSessionRate();
        if (giveUnitSessionRate(unit, rate, &st)) {
            NSLog(@"ios32: output unit %p starts at the guest session's rate at %s: %.0f Hz",
                  unit, at, rate);
            given = true;
        } else if (st) {
            NSLog(@"ios32: output unit %p refused the guest session's rate, %.0f Hz, at %s (%d) "
                  @"and keeps its own", unit, rate, at, st);
        }
    }
    if (era_on) {
        if (giveUnitEraFormat(unit, &st)) {
            NSLog(@"ios32: output unit %p of an iPhone OS 2 guest is given that system's stream "
                  @"format at %s: flags %#x, 2 ch of 8.24",
                  unit, at, (unsigned)kEraUnitFormatFlags);
            given = true;
        } else if (st) {
            NSLog(@"ios32: output unit %p refused the iPhone OS 2 stream format at %s (%d) "
                  @"and keeps its own", unit, at, st);
        }
    }
    if (!given) return;
    started_units_.push_back(unit);
    if (chan) syncChannelFormat(*chan);
}

// The session's rate given again to an output unit that started at it, as
// the rate is now, before the unit is initialised.
//
// The rate the unit was given is the session's when it was made. A guest may
// make its unit first and then make its session active at another rate -- a
// recogniser that prefers 16000 under PlayAndRecord -- and read that rate
// from 'chsr' afterwards, to make its sound at. On the device the unit says
// rate 0 all along (fw.audiohw.RemoteIO.defaults), which can only be the
// hardware's rate, so such a guest is played at the rate it read; here the
// unit is given the rate the session has now, while nothing has been
// started on it. Not a unit the guest set a format on or connected -- it is
// then no longer one of started_units_ -- and not once it is initialised:
// what a device's unit does when the session moves its rate under it was not
// measured.
void AudioBridge::followSessionRate(void* unit, const char* at) {
    if (!unit || !unitSessionRateOn() || !hasStartingFormat(unit)) return;
    RenderChannel* chan = nullptr;
    for (RenderChannel* c : channels_)
        if (c->unit == unit && c->element == 0) chan = c;
    if (chan && chan->guest_set_format) return;
    UnitFormat had;
    const double rate = guestSessionRate();
    if (!unitInputFormat(unit, 0, &had) || had.sample_rate == rate) return;
    int st = 0;
    if (!giveUnitSessionRate(unit, rate, &st)) {
        if (st) {
            NSLog(@"ios32: output unit %p refused the guest session's rate, %.0f Hz, at %s (%d) "
                  @"and keeps %.0f", unit, rate, at, st, had.sample_rate);
        }
        return;
    }
    NSLog(@"ios32: output unit %p follows the guest session's rate at %s: %.0f Hz, where it "
          @"started at %.0f", unit, at, rate, had.sample_rate);
    if (chan) syncChannelFormat(*chan);
}

void AudioBridge::pumpRender(ObjCBridge& objc, GuestMemory& memory, GuestHeap& heap) {
    // Not from inside a guest AudioFile callback. callGuest runs this at the
    // end of the outermost guest call, and one of the calls it can make here is
    // the AudioQueue callback -- which a guest can answer by reading the next
    // packets out of the very file whose read proc is on the stack. See
    // g_in_file_proc: a skipped pump costs a frame of lookahead, a re-entered
    // AudioFile costs an explanation nobody can reach.
    //
    // The open-file test comes first, and it is not a shortcut: g_in_file_proc
    // is thread_local, and a thread_local read is a call into the runtime's
    // TLS machinery rather than a load. This runs at the end of every
    // outermost guest call -- the hottest path the bridge has -- and putting
    // one there cost enough to move a scheduling measurement the suite makes:
    // "a callback that polls leaves the guest thread a real share" measured
    // under its bound twice in a row with the read in front, and over it twice
    // in a row with it behind. `files_` is a member and empty for every app
    // that never opens one, which is all of them but two.
    if (!files_.empty() && g_in_file_proc) return;
    // A fresh share of waiting for each pump: see the settle in pumpChannel.
    // Set at its first wait rather than here, where a read of the clock would
    // be paid at the end of every outermost call.
    settle_until_ = 0.0;
    // By index for the reason pumpQueues' loop is: a render callback is the
    // guest's, and one that sets another callback adds a channel.
    for (size_t ci = 0; ci < channels_.size(); ++ci) pumpChannel(*channels_[ci], objc, memory, heap);
    pumpQueues(objc, memory);
}

bool AudioBridge::queuesWantService() {
    for (GuestQueue* q : queues_) {
        std::lock_guard<AudioLock> lock(q->mu);
        if (!q->finished.empty() || !q->changed.empty()) return true;
    }
    return false;
}

void AudioBridge::noteUnitEvent(const UnitEvent& e) {
    std::lock_guard<std::mutex> lock(unit_events_mu_);
    unit_events_.push_back(e);
}

#include "audio_bridge/pump.mm"

AudioBridge::RenderStats AudioBridge::renderStats() const {
    RenderStats s;
    s.queue_pumps = queue_pumps_;
    for (RenderChannel* c : channels_) {
        std::lock_guard<AudioLock> lock(c->q.mu);
        s.produced += c->q.produced;
        s.consumed += c->q.consumed;
        s.underruns += c->q.underruns;
        s.nonzero += c->nonzero;
        s.railed += c->railed;
        s.slices += c->slices;
        s.silent_slices += c->silent_slices;
        s.gaps += c->gaps;
        s.gap_slices += c->gap_slices;
        s.held += c->held;
        s.repeats += c->repeats;
        s.repeat_runs += c->repeat_runs;
        s.settle_waits += c->settle.waits;
        s.settle_lapsed += c->settle.lapsed;
        s.settle_pump_waits += c->settle.pump_waits;
        s.settle_pump_answered += c->settle.pump_answered;
        s.settle_pump_holds += c->settle.pump_holds;
        s.settle_pump_wait_ms += c->settle.pump_wait_s * 1000.0;
        if (c->settle.pump_wait_worst_s * 1000.0 > s.settle_pump_wait_worst_ms)
            s.settle_pump_wait_worst_ms = c->settle.pump_wait_worst_s * 1000.0;
        // The worst of the units rather than their sum: two streams that each
        // dropped out once did not drop out for twice as long.
        if (c->worst_gap_ms > s.worst_gap_ms) s.worst_gap_ms = c->worst_gap_ms;
        if (c->peak > s.peak) s.peak = c->peak;
    }
    for (GuestQueue* q : queues_) {
        std::lock_guard<AudioLock> lock(q->mu);
        s.produced += q->enqueued;
        s.consumed += q->played;
        s.queue_delivered += q->delivered;
        s.queue_orphaned += q->orphaned;
        s.nonzero += q->nonzero;
        if (q->peak > s.peak) s.peak = q->peak;
    }
    return s;
}

std::vector<std::string> AudioBridge::rateInputReport() const {
    std::vector<std::string> lines;
    for (RenderChannel* c : channels_) {
        const float rate = c->playback_rate.load(std::memory_order_relaxed);
        if (rate == 1.0f) continue;
        std::lock_guard<AudioLock> lock(c->q.mu);
        const double frame = c->planar && c->channels > 1
                                 ? double(c->bytes_per_frame) * c->channels
                                 : double(c->bytes_per_frame ? c->bytes_per_frame : 4);
        // And what the mixer does with it besides the rate: where the input
        // sits and how loud it is turned, as the unit holds them now.
        AudioUnitParameterValue azimuth = 0, distance = 0, gain = 0;
        AudioUnit unit = static_cast<AudioUnit>(c->unit);
        AudioUnitGetParameter(unit, 0 /* Azimuth */, kAudioUnitScope_Input, c->element, &azimuth);
        AudioUnitGetParameter(unit, 2 /* Distance */, kAudioUnitScope_Input, c->element, &distance);
        AudioUnitGetParameter(unit, 3 /* Gain, dB */, kAudioUnitScope_Input, c->element, &gain);
        char buf[400];
        snprintf(buf, sizeof buf,
                 "input %u of unit %p at rate %g (gain %g dB, azimuth %g, distance %g): "
                 "pulls of up to %u frames, %.0f frames rendered (%llu non-zero bytes, "
                 "peak %d), %.0f played, %llu underruns, %llu silent slices of %llu",
                 c->element, c->unit, rate, gain, azimuth, distance,
                 c->pull_frames.load(std::memory_order_relaxed), c->q.produced / frame,
                 (unsigned long long)c->nonzero, c->peak, c->q.consumed / frame,
                 (unsigned long long)c->q.underruns, (unsigned long long)c->silent_slices,
                 (unsigned long long)c->slices);
        lines.emplace_back(buf);
    }
    return lines;
}

// The category the guest's session is in, as the C API names it: what the
// guest set through AudioSessionSetProperty while the host's session is still
// in what that was played as (a recording one is Playback until the guest
// records), and the host's otherwise -- a category set through AVAudioSession
// went to the host's session as the guest gave it. 'acat' answers it, and the
// rate follows it (guestSessionRate).
uint32_t AudioBridge::guestSessionCategory() const {
    const uint32_t now = sessionCategoryCode([[AVAudioSession sharedInstance] category]);
    return guest_category_ && now == guest_category_as_ ? guest_category_ : now;
}

void AudioBridge::observeInterruptions(ObjCBridge& objc) {
    if (interruption_observer_) return;
    // The guest's pre-iOS-7 interruption listener, driven from the notification
    // that replaced it.
    //
    // On the main queue, and not merely dispatched to it: the listener is guest
    // code, and guest code runs on the thread that owns the guest context. The
    // notification itself arrives from AVAudioSession's own thread, where
    // calling in would race whatever the frame loop is doing.
    ObjCBridge* bridge = &objc;
    interruption_observer_ = (void*)[[[NSNotificationCenter defaultCenter]
        addObserverForName:AVAudioSessionInterruptionNotification
                    object:[AVAudioSession sharedInstance]
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* note) {
                    if (!session_listener_ || bridge->isShutDown() ||
                        bridge->isDead()) {
                        return;
                    }
                    NSNumber* type =
                        note.userInfo[AVAudioSessionInterruptionTypeKey];
                    // The C API spells them the other way round from
                    // AVAudioSession: kAudioSessionBeginInterruption is 1 and
                    // kAudioSessionEndInterruption is 0, while
                    // AVAudioSessionInterruptionTypeBegan is 1 and Ended is 0
                    // -- the same two numbers with the same two meanings, which
                    // is worth saying out loud because it looks like a bug.
                    const uint32_t began =
                        [type unsignedIntegerValue] ==
                                AVAudioSessionInterruptionTypeBegan
                            ? 1u : 0u;
                    // The session comes back deactivated, and the guest's
                    // listener is written expecting to be the one that
                    // reactivates it -- AudioSessionSetActive(true) is the
                    // first line of every one of them. It reaches this bridge
                    // as an ordinary call, so nothing is done for it here.
                    std::string err;
                    if (!objcCallListener(*bridge, began, &err)) {
                        NSLog(@"ios32: audio session interruption listener "
                               "FAILED: %s", err.c_str());
                    }
                }] retain];
    NSLog(@"ios32: the guest's audio session interruption listener is armed");
}

bool AudioBridge::objcCallListener(ObjCBridge& objc, uint32_t state,
                                   std::string* err) {
    return objc.callGuestPointer(session_listener_, {session_client_data_, state}, {},
                          nullptr, err);
}

void AudioBridge::stop() {
    if (interruption_observer_) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:(id)interruption_observer_];
        [(id)interruption_observer_ release];
        interruption_observer_ = nullptr;
    }
    session_listener_ = 0;
    for (void* u : running_units_) {
        AudioUnit unit = static_cast<AudioUnit>(u);
        AudioOutputUnitStop(unit);
        // Uninitialised as well as stopped: a merely stopped unit keeps its
        // render callback, and the callback holds a pointer into a channel
        // this session owns.
        AudioUnitUninitialize(unit);
    }
    running_units_.clear();
    // The ring itself stays allocated -- like the rest of a stopped session,
    // it outlives it deliberately, and a real-time callback that fires anyway
    // must find something well formed rather than a buffer of length zero to
    // take a modulus against. Emptying it is moving the read cursor.
    for (RenderChannel* c : channels_) {
        std::lock_guard<AudioLock> lock(c->q.mu);
        c->q.head = c->q.tail;
    }
    // An AudioQueue outlives the guest that made it in the same way an output
    // unit does, and it will go on calling for buffers a dead session cannot
    // fill. Stopping is not enough: the callback holds this queue's address.
    for (GuestQueue* q : queues_) {
        // Off the section: see offTheSection in call_queues_extfile.mm.
        if (q->host && objc_) {
            HostCall off(*objc_);
            AudioQueueDispose(q->host, true);
        }
        std::lock_guard<AudioLock> lock(q->mu);
        q->host = nullptr;
        q->callback = 0;
        q->listener = 0;
        q->buffers.clear();
        q->finished.clear();
        q->changed.clear();
    }
    // A file the guest opened on its own reader holds the addresses of guest
    // functions, and AudioFile will call them from whatever asks it to read
    // next -- an ExtAudioFile still converting, or this same session's last
    // AudioQueue callback on its way out. Closing is what makes sure nothing
    // does. Marked broken first, because closing a writable file flushes it and
    // a flush is a write proc call into a guest that has stopped.
    //
    // The guest memory behind them is left where it is, like the render rings
    // above: a stopped session's memory outlives it deliberately, and there is
    // no heap to hand it back to from here anyway. The records stay too, for
    // the same reason a disposed queue's does -- a token the guest still holds
    // has to answer as a bad parameter rather than as a pointer to freed
    // AudioToolbox state.
    for (GuestFile* f : files_) {
        f->broken = true;
        if (f->host) AudioFileClose(f->host);
        f->host = nullptr;
    }
    // And a stream, for the same reason and on the same terms. It has no
    // thread of its own and calls back only from inside ParseBytes, so nothing
    // reaches the guest through one after this -- but the guest may still hold
    // its token, and a closed stream behind a live token is what `broken` and
    // the null host are for.
    for (GuestFileStream* f : streams_) {
        f->broken = true;
        if (f->host) AudioFileStreamClose(f->host);
        f->host = nullptr;
    }
}

}  // namespace ios32

#endif
