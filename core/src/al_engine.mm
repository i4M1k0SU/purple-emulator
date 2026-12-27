// OpenAL, on AVAudioEngine. See ios32/al_engine.h for what this is and is not.

#include "ios32/al_engine.h"
#include "ios32/audio_mute.h"
#include "ios32/host_defaults.h"
#include "ios32/rust/almix.h"

#include <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <strings.h>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <tuple>
#include <vector>

#if __has_include(<AVFAudio/AVFAudio.h>)
#import <AVFAudio/AVFAudio.h>
#define IOS32_HAVE_AVAUDIO 1
#else
#define IOS32_HAVE_AVAUDIO 0
#endif

extern "C" void* objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void*);

namespace ios32::alengine {

// ---- which framework's rules
//
// The engine answers as Apple's OpenAL does on the platform it runs on --
// macOS's framework on a Mac, iOS's in the app on iOS -- and the two do not
// answer alike: iOS's raises other errors, keeps an offset set before a play
// for that play, has fewer extensions and no roger beep or distortion, and
// more (docs/audio.md, "What the engine answers on iOS"). Which one is the
// platform's unless m32run chose (alengine::SetIOSLawForTesting: m32run
// --aldiff with IOS32_ALDIFF_LAW, --alsound for what is heard), so that a Mac
// holds the engine to iOS's answers too; alengine::Reset() puts the
// platform's back. Here, outside the AVFAudio half, because the extension and
// enum tables below are the law's too.

namespace {

std::atomic<int> g_law{-1};  // -1 the platform's, 1 iOS's, 0 macOS's

bool iosLaw() {
#if TARGET_OS_IPHONE
    const bool platform = true;
#else
    const bool platform = false;
#endif
    const int law = g_law.load(std::memory_order_relaxed);
    return law < 0 ? platform : law != 0;
}

}  // namespace

// ---- the extension and enum tables
//
// Taken from Apple's OpenAL, asked through the bridge on macOS 26.7 (m32run
// --aldiff): the lists alGetString and alcGetString answer, and every name
// alGetEnumValue knows of the 286 asked -- the specification's, the
// extensions', Apple's own (ALC_EXT_MAC_OSX, ALC_EXT_ASA) and some it does
// not have. And iOS's, asked the same in the iOS 27.2 simulator (the app's
// run of the same script, and alGetString and alcGetString asked by a
// program of their own): AL_EXT_float32, ALC_EXT_ASA_DISTORTION and
// ALC_EXT_ASA_ROGER_BEEP are not in its lists and ALC_EXT_OUTPUT_CAPTURER
// is, and it knows 64 of the names macOS's knows not at all -- the float
// formats, the distortion, the roger beep, the reverb's quality and preset,
// the named room types, four of the rendering names -- and one macOS's does
// not. Kept here rather than asked, because the point of this file is to
// answer without the framework; and needing nothing but the C library, outside
// the AVFAudio half below, because the libc bridge answers the two strings
// from them on either backend -- alGetString's other strings too (StringOf),
// and which enums have one: AL_INVALID_ENUM is the answer for the rest.

namespace {

constexpr const char kAlExtensions[] =
    "AL_EXT_OFFSET AL_EXT_LINEAR_DISTANCE AL_EXT_EXPONENT_DISTANCE AL_EXT_float32 "
    "AL_EXT_STATIC_BUFFER AL_EXT_SOURCE_NOTIFICATIONS AL_EXT_SOURCE_SPATIALIZATION";
constexpr const char kAlcExtensions[] =
    "ALC_EXT_CAPTURE ALC_ENUMERATION_EXT ALC_EXT_MAC_OSX ALC_EXT_ASA "
    "ALC_EXT_ASA_DISTORTION ALC_EXT_ASA_ROGER_BEEP";
constexpr const char kAlExtensionsIOS[] =
    "AL_EXT_OFFSET AL_EXT_LINEAR_DISTANCE AL_EXT_EXPONENT_DISTANCE AL_EXT_STATIC_BUFFER "
    "AL_EXT_SOURCE_NOTIFICATIONS AL_EXT_SOURCE_SPATIALIZATION";
constexpr const char kAlcExtensionsIOS[] =
    "ALC_EXT_CAPTURE ALC_ENUMERATION_EXT ALC_EXT_MAC_OSX ALC_EXT_ASA ALC_EXT_OUTPUT_CAPTURER";

// Which framework knows a name: both, macOS's alone, iOS's alone.
enum : unsigned char { kBoth = 3, kMac = 1, kIOS = 2 };
struct EnumName {
    const char* name;
    int value;
    unsigned char known = kBoth;
};
// In strcmp order, for the binary search. A name is matched exactly, case and
// all -- "al_gain" and "AL_GAIN " are no name -- and the framework knows the
// same names whether alGetEnumValue or alcGetEnumValue asks, with a device or
// without, with a context current or none. It does not know some it might:
// AL_BITS, AL_CHANNELS, AL_STATIC, AL_STREAMING and AL_UNDETERMINED among the
// core enums, the IMA4 and multichannel formats, AL_QUEUE_HAS_LOOPED.
constexpr EnumName kEnumNames[] = {
    {"ALC_ALL_ATTRIBUTES", 0x1003}, {"ALC_ASA_DISTORTION_ENABLE", 0x6473656e, kMac},
    {"ALC_ASA_DISTORTION_MIX", 0x64736d78, kMac}, {"ALC_ASA_DISTORTION_ON", 0x64736f6e, kMac},
    {"ALC_ASA_DISTORTION_PRESET", 0x64737073, kMac}, {"ALC_ASA_DISTORTION_TYPE", 0x64737470, kMac},
    {"ALC_ASA_DISTORTION_TYPE_AlienChatter", 0x11, kMac}, {"ALC_ASA_DISTORTION_TYPE_BitBrush", 0, kMac},
    {"ALC_ASA_DISTORTION_TYPE_BrokenSpeaker", 0x3, kMac}, {"ALC_ASA_DISTORTION_TYPE_BufferBeats", 0x1, kMac},
    {"ALC_ASA_DISTORTION_TYPE_Cellphone", 0x4, kMac}, {"ALC_ASA_DISTORTION_TYPE_CosmicInteference", 0x12, kMac},
    {"ALC_ASA_DISTORTION_TYPE_Decimated1", 0x5, kMac}, {"ALC_ASA_DISTORTION_TYPE_Decimated2", 0x6, kMac},
    {"ALC_ASA_DISTORTION_TYPE_Decimated3", 0x7, kMac}, {"ALC_ASA_DISTORTION_TYPE_Decimated4", 0x8, kMac},
    {"ALC_ASA_DISTORTION_TYPE_DistortedFunk", 0x9, kMac},
    {"ALC_ASA_DISTORTION_TYPE_DistortionCubed", 0xa, kMac},
    {"ALC_ASA_DISTORTION_TYPE_DistortionSquared", 0xb, kMac}, {"ALC_ASA_DISTORTION_TYPE_Echo1", 0xc, kMac},
    {"ALC_ASA_DISTORTION_TYPE_Echo2", 0xd, kMac}, {"ALC_ASA_DISTORTION_TYPE_EchoTight1", 0xe, kMac},
    {"ALC_ASA_DISTORTION_TYPE_EchoTight2", 0xf, kMac}, {"ALC_ASA_DISTORTION_TYPE_EverythingBroken", 0x10, kMac},
    {"ALC_ASA_DISTORTION_TYPE_GoldenPi", 0x13, kMac}, {"ALC_ASA_DISTORTION_TYPE_LoFi", 0x2, kMac},
    {"ALC_ASA_DISTORTION_TYPE_RadioTower", 0x14, kMac}, {"ALC_ASA_DISTORTION_TYPE_Waves", 0x15, kMac},
    {"ALC_ASA_OBSTRUCTION", 0x6f627374}, {"ALC_ASA_OCCLUSION", 0x6f63636c},
    {"ALC_ASA_REVERB_EQ_BANDWITH", 0x72766562}, {"ALC_ASA_REVERB_EQ_FREQ", 0x72766566},
    {"ALC_ASA_REVERB_EQ_GAIN", 0x72766567}, {"ALC_ASA_REVERB_GLOBAL_LEVEL", 0x7276676c},
    {"ALC_ASA_REVERB_ON", 0x72766f6e}, {"ALC_ASA_REVERB_PRESET", 0x72767073, kMac},
    {"ALC_ASA_REVERB_QUALITY", 0x72767174, kMac}, {"ALC_ASA_REVERB_QUALITY_High", 0x60, kMac},
    {"ALC_ASA_REVERB_QUALITY_Low", 0x20, kMac}, {"ALC_ASA_REVERB_QUALITY_Max", 0x7f, kMac},
    {"ALC_ASA_REVERB_QUALITY_Medium", 0x40, kMac}, {"ALC_ASA_REVERB_QUALITY_Min", 0, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE", 0x72767274}, {"ALC_ASA_REVERB_ROOM_TYPE_Cathedral", 0x8, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE_LargeChamber", 0x7, kMac}, {"ALC_ASA_REVERB_ROOM_TYPE_LargeHall", 0x4, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE_LargeHall2", 0xc, kMac}, {"ALC_ASA_REVERB_ROOM_TYPE_LargeRoom", 0x2, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE_LargeRoom2", 0x9, kMac}, {"ALC_ASA_REVERB_ROOM_TYPE_MediumChamber", 0x6, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE_MediumHall", 0x3, kMac}, {"ALC_ASA_REVERB_ROOM_TYPE_MediumHall2", 0xa, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE_MediumHall3", 0xb, kMac}, {"ALC_ASA_REVERB_ROOM_TYPE_MediumRoom", 0x1, kMac},
    {"ALC_ASA_REVERB_ROOM_TYPE_Plate", 0x5, kMac}, {"ALC_ASA_REVERB_ROOM_TYPE_SmallRoom", 0, kMac},
    {"ALC_ASA_REVERB_SEND_LEVEL", 0x7276736c}, {"ALC_ASA_ROGER_BEEP_ENABLE", 0x7262656e, kMac},
    {"ALC_ASA_ROGER_BEEP_GAIN", 0x7262676e, kMac}, {"ALC_ASA_ROGER_BEEP_ON", 0x72626f6e, kMac},
    {"ALC_ASA_ROGER_BEEP_PRESET", 0x72627073, kMac}, {"ALC_ASA_ROGER_BEEP_SENSITIVITY", 0x7262736e, kMac},
    {"ALC_ASA_ROGER_BEEP_SENSITIVITY_Heavy", 0x2, kMac}, {"ALC_ASA_ROGER_BEEP_SENSITIVITY_Light", 0, kMac},
    {"ALC_ASA_ROGER_BEEP_SENSITIVITY_Medium", 0x1, kMac}, {"ALC_ASA_ROGER_BEEP_TYPE", 0x72627470, kMac},
    {"ALC_ATTRIBUTES_SIZE", 0x1002}, {"ALC_CAPTURE_DEFAULT_DEVICE_SPECIFIER", 0x311},
    {"ALC_CAPTURE_DEVICE_SPECIFIER", 0x310}, {"ALC_CAPTURE_SAMPLES", 0x312},
    {"ALC_CONVERT_DATA_UPON_LOADING", 0xf001, kMac}, {"ALC_DEFAULT_DEVICE_SPECIFIER", 0x1004},
    {"ALC_DEVICE_SPECIFIER", 0x1005}, {"ALC_EXTENSIONS", 0x1006}, {"ALC_FALSE", 0},
    {"ALC_FREQUENCY", 0x1007}, {"ALC_INVALID", 0}, {"ALC_INVALID_CONTEXT", 0xa002},
    {"ALC_INVALID_DEVICE", 0xa001}, {"ALC_INVALID_ENUM", 0xa003}, {"ALC_INVALID_VALUE", 0xa004},
    {"ALC_IPHONE_SPATIAL_RENDERING_QUALITY_HEADPHONES", 0x68647068, kIOS},
    {"ALC_MAC_OSX_CONVERT_DATA_UPON_LOADING", 0xf001, kMac},
    {"ALC_MAC_OSX_RENDER_CHANNEL_COUNT_MULTICHANNEL", 0x72636d63},
    {"ALC_MAC_OSX_RENDER_CHANNEL_COUNT_STEREO", 0x72637374},
    {"ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_HIGH", 0x72716869},
    {"ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_LOW", 0x72646c6f}, {"ALC_MAJOR_VERSION", 0x1000},
    {"ALC_MINOR_VERSION", 0x1001}, {"ALC_MIXER_MAXIMUM_BUSSES", 0xf004},
    {"ALC_MIXER_OUTPUT_RATE", 0xf003}, {"ALC_MONO_SOURCES", 0x1010}, {"ALC_NO_ERROR", 0},
    {"ALC_OUT_OF_MEMORY", 0xa005}, {"ALC_REFRESH", 0x1008}, {"ALC_RENDER_CHANNEL_COUNT", 0xf005},
    {"ALC_RENDER_CHANNEL_COUNT_MULTICHANNEL", 0x72636d63, kMac},
    {"ALC_RENDER_CHANNEL_COUNT_STEREO", 0x72637374, kMac}, {"ALC_SPATIAL_RENDERING_QUALITY", 0xf002},
    {"ALC_SPATIAL_RENDERING_QUALITY_HIGH", 0x72716869, kMac},
    {"ALC_SPATIAL_RENDERING_QUALITY_LOW", 0x72646c6f, kMac}, {"ALC_STEREO_SOURCES", 0x1011},
    {"ALC_SYNC", 0x1009}, {"ALC_TRUE", 0x1}, {"AL_BUFFER", 0x1009},
    {"AL_BUFFERS_PROCESSED", 0x1016}, {"AL_BUFFERS_QUEUED", 0x1015}, {"AL_BYTE_OFFSET", 0x1026},
    {"AL_CONE_INNER_ANGLE", 0x1001}, {"AL_CONE_OUTER_ANGLE", 0x1002},
    {"AL_CONE_OUTER_GAIN", 0x1022}, {"AL_DIRECTION", 0x1005}, {"AL_DISTANCE_MODEL", 0xd000},
    {"AL_DOPPLER_FACTOR", 0xc000}, {"AL_DOPPLER_VELOCITY", 0xc001},
    {"AL_EXPONENT_DISTANCE", 0xd005}, {"AL_EXPONENT_DISTANCE_CLAMPED", 0xd006},
    {"AL_EXTENSIONS", 0xb004}, {"AL_FALSE", 0}, {"AL_FORMAT_MONO16", 0x1101},
    {"AL_FORMAT_MONO8", 0x1100}, {"AL_FORMAT_MONO_FLOAT32", 0x10010, kMac},
    {"AL_FORMAT_STEREO16", 0x1103}, {"AL_FORMAT_STEREO8", 0x1102},
    {"AL_FORMAT_STEREO_FLOAT32", 0x10011, kMac}, {"AL_FREQUENCY", 0x2001}, {"AL_GAIN", 0x100a},
    {"AL_INITIAL", 0x1011}, {"AL_INVALID_ENUM", 0xa002}, {"AL_INVALID_NAME", 0xa001},
    {"AL_INVALID_OPERATION", 0xa004}, {"AL_INVALID_VALUE", 0xa003}, {"AL_INVERSE_DISTANCE", 0xd001},
    {"AL_INVERSE_DISTANCE_CLAMPED", 0xd002}, {"AL_LINEAR_DISTANCE", 0xd003},
    {"AL_LINEAR_DISTANCE_CLAMPED", 0xd004}, {"AL_LOOPING", 0x1007}, {"AL_MAX_DISTANCE", 0x1023},
    {"AL_MAX_GAIN", 0x100e}, {"AL_MIN_GAIN", 0x100d}, {"AL_NONE", 0}, {"AL_NO_ERROR", 0},
    {"AL_ORIENTATION", 0x100f}, {"AL_OUT_OF_MEMORY", 0xa005}, {"AL_PAUSED", 0x1013},
    {"AL_PENDING", 0x2011}, {"AL_PITCH", 0x1003}, {"AL_PLAYING", 0x1012}, {"AL_POSITION", 0x1004},
    {"AL_PROCESSED", 0x2012}, {"AL_REFERENCE_DISTANCE", 0x1020}, {"AL_RENDERER", 0xb003},
    {"AL_ROLLOFF_FACTOR", 0x1021}, {"AL_SAMPLE_OFFSET", 0x1025}, {"AL_SEC_OFFSET", 0x1024},
    {"AL_SIZE", 0x2004}, {"AL_SOURCE_RELATIVE", 0x202}, {"AL_SOURCE_STATE", 0x1010},
    {"AL_SOURCE_TYPE", 0x1027}, {"AL_SPEED_OF_SOUND", 0xc003}, {"AL_STOPPED", 0x1014},
    {"AL_TRUE", 0x1}, {"AL_UNUSED", 0x2010}, {"AL_VELOCITY", 0x1006}, {"AL_VENDOR", 0xb001},
    {"AL_VERSION", 0xb002},
};

// Whether `name` is anywhere in `list`, case aside: the framework answers
// "al_ext_offset", "AL_EXT_OFFSET " and "" present, and "AL_EXT_IMA4" not.
bool inList(const char* list, const char* name) {
    if (!name) return false;
    const size_t n = strlen(name), m = strlen(list);
    for (size_t at = 0; at + n <= m; ++at)
        if (strncasecmp(list + at, name, n) == 0) return true;
    return false;
}

}  // namespace

const char* ExtensionNames() { return iosLaw() ? kAlExtensionsIOS : kAlExtensions; }
const char* ContextExtensionNames() { return iosLaw() ? kAlcExtensionsIOS : kAlcExtensions; }

// The vendor is the iPhone 5's, "Apple Inc." (iOS 9.0.2, tools/devprobe's
// fw.openal.alGetString), whatever the law: macOS's framework says "Apple
// Computer Inc.", and so did this until the device was asked; nothing compares
// the string with a framework's, and a guest is an iOS app. The renderer and
// the version are the same on both, the error names OpenAL 1.1's.
const char* StringOf(int param) {
    switch (static_cast<unsigned>(param)) {
        case 0xB001: return "Apple Inc.";  // AL_VENDOR
        case 0xB002: return "1.1";         // AL_VERSION
        case 0xB003: return "Software";    // AL_RENDERER
        case 0xB004: return ExtensionNames();
        case 0: return "No Error";
        case 0xA001: return "Invalid Name";
        case 0xA002: return "Invalid Enum";
        case 0xA003: return "Invalid Value";
        case 0xA004: return "Invalid Operation";
        case 0xA005: return "Out of Memory";
        default: return nullptr;
    }
}
bool IsExtensionPresent(const char* name) { return inList(ExtensionNames(), name); }
bool ContextIsExtensionPresent(void*, const char* name) { return inList(ContextExtensionNames(), name); }

int GetEnumValue(const char* name) {
    if (!name) return -1;
    const EnumName* end = kEnumNames + sizeof kEnumNames / sizeof kEnumNames[0];
    const EnumName* it = std::lower_bound(kEnumNames, end, name, [](const EnumName& e, const char* n) {
        return strcmp(e.name, n) < 0;
    });
    if (it == end || strcmp(it->name, name) != 0) return -1;
    return it->known & (iosLaw() ? kIOS : kMac) ? it->value : -1;
}

#if !IOS32_HAVE_AVAUDIO

// No AVFAudio: every call is a no-op. Nothing here builds for a platform
// without it, but the file compiles either way rather than being
// conditionally listed in two build systems.
void* OpenDevice(const char*) { return nullptr; }
bool CloseDevice(void*) { return false; }
void* CreateContext(void*, const int*) { return nullptr; }
void DestroyContext(void*) {}
bool MakeContextCurrent(void*) { return false; }
void* GetCurrentContext() { return nullptr; }
void* GetContextsDevice(void*) { return nullptr; }
void ProcessContext(void*) {}
void SuspendContext(void*) {}
int GetContextError(void*) { return 0; }
void GetContextIntegers(void*, int, int, int*) {}
void GenBuffers(int, unsigned*) {}
void DeleteBuffers(int, const unsigned*) {}
void BufferData(unsigned, int, const void*, int, int) {}
bool IsBuffer(unsigned) { return false; }
void GetBufferi(unsigned, int, int*) {}
void GetBufferf(unsigned, int, float*) {}
void GetBufferfv(unsigned, int, float*) {}
void BufferSet(unsigned, int) {}
void GetBuffer3(unsigned, int) {}
void GenSources(int, unsigned*) {}
void DeleteSources(int, const unsigned*) {}
bool IsSource(unsigned) { return false; }
void SourcePlay(unsigned) {}
void SourceStop(unsigned) {}
void SourcePause(unsigned) {}
void SourceRewind(unsigned) {}
void Sourcef(unsigned, int, float) {}
void Source3f(unsigned, int, float, float, float) {}
void Sourcefv(unsigned, int, const float*) {}
void Sourcei(unsigned, int, int) {}
void Source3i(unsigned, int, int, int, int) {}
void Sourceiv(unsigned, int, const int*) {}
void GetSourcef(unsigned, int, float*) {}
void GetSource3f(unsigned, int, float*, float*, float*) {}
void GetSourcefv(unsigned, int, float*) {}
void GetSourcei(unsigned, int, int*) {}
void GetSource3i(unsigned, int, int*, int*, int*) {}
void GetSourceiv(unsigned, int, int*) {}
void SourceQueueBuffers(unsigned, int, const unsigned*) {}
void SourceUnqueueBuffers(unsigned, int, unsigned*) {}
// AL_INVALID_OPERATION: there is nothing to keep a value in, and a read that
// answered success would hand the guest words nobody wrote.
int ASASet(bool, unsigned, unsigned, const void*, unsigned) { return 0xA004; }
int ASAGet(bool, unsigned, unsigned, void*, unsigned*) { return 0xA004; }
int SourceAddNotification(unsigned, unsigned, uint64_t) { return 0; }
void SourceRemoveNotification(unsigned, unsigned, uint64_t) {}
void Listenerf(int, float) {}
void Listener3f(int, float, float, float) {}
void Listenerfv(int, const float*) {}
void Listeneri(int, int) {}
void Listener3i(int, int, int, int) {}
void Listeneriv(int, const int*) {}
void GetListenerf(int, float*) {}
void GetListener3f(int, float*, float*, float*) {}
void GetListenerfv(int, float*) {}
void GetListeneri(int, int*) {}
void GetListener3i(int, int*, int*, int*) {}
void GetListeneriv(int, int*) {}
void DistanceModel(int) {}
void DopplerFactor(float) {}
void DopplerVelocity(float) {}
void SpeedOfSound(float) {}
double GetGlobal(int) { return 0.0; }
int GetError() { return 0; }
float SourcePan(unsigned) { return 0.0f; }
void TapStart() {}
void TapStop() {}
size_t TapTake(std::vector<float>* lr, double* rate, int64_t* first) {
    lr->clear();
    *rate = 0;
    *first = -1;
    return 0;
}
int64_t MixerTimeNow() { return -1; }
void SetIOSLawForTesting(int) {}
void HeardForTesting(unsigned, float* left, float* right, float* rate) { *left = *right = *rate = 0.0f; }
int VoicesRendering() { return 0; }
size_t HandoverHeld() { return 0; }
bool SetManualRenderingForTesting(double, unsigned) { return false; }
bool RenderForTesting(unsigned, float*, float*) { return false; }
void Notify(SystemEvent) {}
void SystemEventsDrain() {}
void SessionActivated() {}
void StopEngineAsTheSystemWould(bool) {}
void PostConfigurationChange() {}
bool EngineRunning() { return false; }
void RefuseStartsForTesting(bool) {}
void StartsTried(uint64_t* all, uint64_t* by_guests) { *all = *by_guests = 0; }
void SetStartHoldForTesting(double) {}
void SystemAnswers(uint64_t* answered, uint64_t* elsewhere) { *answered = *elsewhere = 0; }
void OnHandedBackForTesting(void (*)()) {}
void DelaySystemQueueForTesting(int) {}
void Report() {}
void Reset() {}

#else

namespace {

// The enum values, written down rather than included: this file must not pull
// in OpenAL's headers, which is half the point of it existing. They are fixed
// by the specification and have not moved since 2005.
constexpr int kFormatMono8 = 0x1100, kFormatMono16 = 0x1101;
constexpr int kFormatStereo8 = 0x1102, kFormatStereo16 = 0x1103;
// AL_EXT_float32's, which Apple's OpenAL takes without being asked.
constexpr int kFormatMonoFloat32 = 0x10010, kFormatStereoFloat32 = 0x10011;
constexpr int kSourceRelative = 0x202, kConeInnerAngle = 0x1001;
constexpr int kConeOuterAngle = 0x1002, kPitch = 0x1003, kPosition = 0x1004;
constexpr int kDirection = 0x1005, kVelocity = 0x1006, kLooping = 0x1007;
constexpr int kBuffer = 0x1009, kGain = 0x100A, kMinGain = 0x100D;
constexpr int kMaxGain = 0x100E, kOrientation = 0x100F;
constexpr int kSourceState = 0x1010, kBuffersQueued = 0x1015;
constexpr int kBuffersProcessed = 0x1016, kReferenceDistance = 0x1020;
constexpr int kRolloffFactor = 0x1021, kConeOuterGain = 0x1022;
constexpr int kMaxDistance = 0x1023, kSecOffset = 0x1024;
constexpr int kSampleOffset = 0x1025, kByteOffset = 0x1026;
constexpr int kSourceType = 0x1027;
constexpr int kStatic = 0x1028, kStreaming = 0x1029, kUndetermined = 0x1030;
constexpr int kInitial = 0x1011, kPlaying = 0x1012;
constexpr int kPaused = 0x1013, kStopped = 0x1014;
constexpr int kBufferFrequency = 0x2001, kBufferBits = 0x2002;
constexpr int kBufferChannels = 0x2003, kBufferSize = 0x2004;
constexpr int kDopplerFactor = 0xC000, kDopplerVelocity = 0xC001;
constexpr int kSpeedOfSound = 0xC003, kDistanceModel = 0xD000;
constexpr int kInverseDistance = 0xD001, kInverseDistanceClamped = 0xD002;
constexpr int kLinearDistance = 0xD003, kLinearDistanceClamped = 0xD004;
constexpr int kExponentDistance = 0xD005, kExponentDistanceClamped = 0xD006;
constexpr int kNoError = 0, kInvalidName = 0xA001, kInvalidEnum = 0xA002;
constexpr int kInvalidValue = 0xA003, kInvalidOperation = 0xA004;
constexpr int kAlcInvalidDevice = 0xA001, kAlcInvalidContext = 0xA002;
constexpr int kAlcInvalidEnum = 0xA003, kAlcInvalidValue = 0xA004;
constexpr int kAlcMajorVersion = 0x1000, kAlcMinorVersion = 0x1001;
constexpr int kAlcAttributesSize = 0x1002, kAlcAllAttributes = 0x1003;
constexpr int kAlcCaptureSamples = 0x312, kAlcFrequency = 0x1007;
// What macOS's OpenAL leaves for alGetError when a buffer with nothing in it
// -- never filled, or the null name -- is queued: CoreAudio's
// kAudio_ParamError, handed through as an AL error. Measured, and answered the
// same here so that a guest that compares against AL_NO_ERROR sees what it
// saw.
constexpr int kParamErr = -50;
// What it leaves when a source whose queue holds the null buffer alone -- once
// or more, as it may once filled (an unfilled one is not queued) -- is played:
// -1, and the source stays as it was. iOS's leaves the same for a queue of
// nothing but the null buffer and buffers never filled, and for a play from an
// offset at the very end of the queue (see Rules).
constexpr int kNothingToPlay = -1;

// ---- the two frameworks' answers
//
// Where Apple's OpenAL on iOS answers otherwise than on macOS, each a rule of
// its own, decided here and nowhere else: the answering layer below asks
// law() and never the platform. macOS's are measured with m32run --aldiff;
// iOS's with the same script in the app in the iOS 27.2 simulator (IOS32_ALDIFF,
// and an iPhone on iOS 27.0.1 answered the same but in six timing steps) and
// with a program of its own asking one question a launch in the simulator
// (docs/audio.md, "What the engine answers on iOS"). And where an iPhone 5 on
// iOS 9.0.2 has been asked the same (tools/devprobe's fw.openal lines,
// 2026-12-19), iOS's rules are its answers: every value below it was asked
// agrees with it, the simulator's included, but for the order of
// held_before_format, which the simulator was never asked. What is heard
// differs too, and is iosLaw()'s directly (see "what is heard").
struct Rules {
    // A name that is no source of the current context's: AL_INVALID_NAME on
    // macOS, AL_INVALID_VALUE on iOS -- every source call, alDeleteSources too.
    int no_source;
    // Whether alIsSource and alIsBuffer of a name that is none raise an error
    // (macOS: AL_INVALID_NAME for a source, AL_INVALID_VALUE for a buffer, and
    // alIsSource with no context the no-context error), or raise nothing.
    bool is_raises;
    // What a call made with no context current leaves: a source call's, and
    // that of alGenSources, alDeleteSources, the listener's calls and the
    // global state's. 0xA002 (AL_INVALID_ENUM's number) for every call on
    // macOS; on iOS AL_INVALID_VALUE -- the no-source answer -- and
    // AL_INVALID_OPERATION. The call does nothing. Not the buffer calls:
    // buffers are the process's, and are made, filled, asked about and deleted
    // with no context and no device at all.
    int no_context_source, no_context_other;
    // The null buffer before the process has made a buffer: what its getters
    // and alBufferData leave (see nullBuffer).
    int null_buffer_before;
    // AL_FORMAT_MONO_FLOAT32 and AL_FORMAT_STEREO_FLOAT32: taken by macOS's,
    // which names AL_EXT_float32; refused with AL_INVALID_VALUE by iOS's.
    bool float_formats;
    // An offset set while a source is not playing (see "the offsets"): macOS's
    // makes the source initial and drops it at the next play; iOS's keeps one
    // set while initial for that play and takes one set while paused or
    // stopped without a word and keeps it nowhere.
    bool offset_waits_for_play;
    // AL_MAX_DISTANCE and AL_CONE_OUTER_GAIN of 0 (and -0): taken by macOS's,
    // AL_INVALID_VALUE on iOS, as below 0 on both.
    bool zero_distance_refused;
    // A negative listener gain: AL_INVALID_VALUE on macOS; taken and read back
    // on iOS (measured), and taken here as not heard -- inferred, not heard
    // or logged: the framework hands its mixer the gain in decibels, and the
    // mixer refuses what is no number, so the gain before it would stay.
    bool negative_listener_gain;
    // AL_BUFFER set to a name that is no buffer.
    int not_a_buffer;
    // AL_SPEED_OF_SOUND of 0 or less.
    int bad_speed_of_sound;
    // A buffer never filled: refused by alSourceQueueBuffers on macOS (-50); on
    // iOS queued, and never heard -- passed over at once and counted processed,
    // as the filled null buffer is on both -- and a queue of nothing else is
    // not played (-1). The null buffer before the process has made a buffer is
    // AL_INVALID_OPERATION there, and queues nothing.
    bool unfilled_queues;
    // AL_EXT_SOURCE_NOTIFICATIONS for a name that is no source of the current
    // context's, or with no context: answered 0 and kept nowhere on macOS,
    // AL_INVALID_VALUE on iOS.
    bool notification_needs_source;
    // ALC_EXT_ASA: whether the roger beep, the distortion and the reverb's
    // quality are there (iOS's answers every get and set of them
    // AL_INVALID_NAME); what the room type reads before it is set; and the
    // highest reverb EQ frequency kept -- iOS's takes up to 20000, as macOS's,
    // and reads back no more than 10000.
    bool asa_beep_distortion_quality;
    uint32_t room_type_initial;
    float eq_freq_kept_up_to;
    // ALC: a device closed a second time (ALC_TRUE on macOS; ALC_FALSE and
    // ALC_INVALID_ENUM on iOS); alcGetError of a device that is not open
    // (ALC_INVALID_DEVICE on macOS; on iOS the ALC error there is, as for no
    // device); and alcGetIntegerv(ALC_CAPTURE_SAMPLES) of no device, which
    // leaves its error for alGetError (ALC_INVALID_DEVICE, ALC_INVALID_VALUE).
    bool closed_device_refused;
    bool alc_error_of_any_device;
    int capture_samples_without_device;
    // ALC: alcOpenDevice while a device is open. macOS's opens another device
    // (the engine, which has one, answers the one it has again: not copied);
    // iOS's answers no device, and leaves no error, AL or ALC -- in the A/B
    // crawl of 2026-12-17 the bridge logged "answered no device (1 open in
    // this session)" in the framework's arm of 34 of its keys, the call after
    // raised no AL error, and a guest that printed alcGetError's answer there
    // printed 0. A guest that opens its device again on a later screen goes on
    // with the one it has; given it again, it made a second context, made that
    // current, and every source of the first was no source: nothing it played
    // was heard.
    bool one_device;
    // How many sources a context plays at once, and how many of them mono
    // (see mayPlay).
    size_t voices, mono_voices;
    // alBufferData of a buffer a source holds, in a format there is none of:
    // macOS's refuses the format first (AL_INVALID_VALUE, measured on macOS
    // 26.7); iOS's that the buffer is held (AL_INVALID_OPERATION, an iPhone 5
    // on iOS 9.0.2: tools/devprobe's fw.openal.aldiff.bufferData). Both refuse
    // no bytes, or no data, before either (AL_INVALID_VALUE: the iPhone 5's
    // fw.openal.emptyFill, every state of the buffer, held by a source too).
    bool held_before_format;
    // alListener3f of AL_POSITION with a NaN in it: AL_INVALID_VALUE on macOS
    // (measured on macOS 26.7), nothing on iOS (the iPhone 5's
    // fw.openal.listenerNaN.alListener3f.AL_POSITION); neither takes it. By
    // alListenerfv it is AL_INVALID_VALUE on both, and the velocity's NaN is
    // taken on both by either call (see Listener3f).
    int listener_position_nan;
    // A NaN in a source's velocity or direction, by alSource3f or alSourcefv:
    // taken on macOS, without a word (measured on macOS 26.7 by m32run
    // --aldiff's "iphone 5/" steps); AL_INVALID_VALUE and not taken on iOS
    // (the iPhone 5's fw.openal.listenerNaN.alSource3f and alSourcefv lines,
    // and the iOS 27.2 simulator's framework the same). One in its position is
    // AL_INVALID_VALUE on both, and not taken.
    bool source_direction_nan_refused;
    // alcGetIntegerv of ALC_ATTRIBUTES_SIZE or ALC_ALL_ATTRIBUTES of the
    // device with no context current, which writes nothing: macOS's raises
    // nothing (measured on macOS 26.7, before a context and once none was
    // current); iOS's leaves ALC_INVALID_VALUE for alcGetError of the device
    // (the iPhone 5's fw.openal.device, asked before any context was made;
    // with none current after one was, by analogy).
    int attributes_without_context;
};

constexpr Rules kMacRules = {
    .no_source = kInvalidName,
    .is_raises = true,
    .no_context_source = kInvalidEnum,
    .no_context_other = kInvalidEnum,
    .null_buffer_before = kInvalidOperation,
    .float_formats = true,
    .offset_waits_for_play = false,
    .zero_distance_refused = false,
    .negative_listener_gain = false,
    .not_a_buffer = kInvalidValue,
    .bad_speed_of_sound = kInvalidValue,
    .unfilled_queues = false,
    .notification_needs_source = false,
    .asa_beep_distortion_quality = true,
    .room_type_initial = 0,
    .eq_freq_kept_up_to = 20000.0f,
    .closed_device_refused = false,
    .alc_error_of_any_device = false,
    .capture_samples_without_device = kAlcInvalidDevice,
    .one_device = false,
    .voices = 64,
    .mono_voices = 64,
    .held_before_format = false,
    .listener_position_nan = kInvalidValue,
    .source_direction_nan_refused = false,
    .attributes_without_context = kNoError,
};

constexpr Rules kIOSRules = {
    .no_source = kInvalidValue,
    .is_raises = false,
    .no_context_source = kInvalidValue,
    .no_context_other = kInvalidOperation,
    .null_buffer_before = kInvalidValue,
    .float_formats = false,
    .offset_waits_for_play = true,
    .zero_distance_refused = true,
    .negative_listener_gain = true,
    .not_a_buffer = kInvalidOperation,
    .bad_speed_of_sound = kInvalidOperation,
    .unfilled_queues = true,
    .notification_needs_source = true,
    .asa_beep_distortion_quality = false,
    .room_type_initial = 0xFFFFFFFFu,
    .eq_freq_kept_up_to = 10000.0f,
    .closed_device_refused = true,
    .alc_error_of_any_device = true,
    .capture_samples_without_device = kAlcInvalidValue,
    .one_device = true,
    .voices = 32,
    .mono_voices = 31,
    .held_before_format = true,
    .listener_position_nan = kNoError,
    .source_direction_nan_refused = true,
    .attributes_without_context = kAlcInvalidValue,
};

const Rules& law() { return iosLaw() ? kIOSRules : kMacRules; }

// What a source with no buffer of a rate of its own is reckoned at, and the
// hardware's rate before one is read.
constexpr double kRate = 44100.0;
// What a play past the framework's limit on the voices it plays at once
// leaves for alGetError, measured on macOS 26.7 and in the iOS 27.2 simulator:
// -1, the source as it was (see mayPlay).
constexpr int kNoVoice = -1;

// The mixer every source is heard through (rust/crates/ios32-almix, and
// ios32/rust/almix.h for its calls): one for the process, made when first
// needed and never destroyed, as W() below is not -- its API side used under
// this file's lock, its render side by the engine's source node, on the output
// unit's thread. It mixes every playing source into the output inside each
// render cycle, as Apple's OpenAL does (iOS's is a 32-bus spatial mixer feeding
// RemoteIO, measured in the simulator): a play is heard from the next render,
// as the framework's is, where a player node a source started 25 to 45 ms
// late. What a source answers -- its state, its offsets, its processed count
// -- is this file's to decide, from what the mixer says of its voice: where it
// is, exactly, once a render; and the mixer's to do, from what this file tells
// it: which buffers, from where, looping or not, at which gains and rate.
struct Mixer {
    Ios32AlmixApi* api = nullptr;
    Ios32AlmixRender* render = nullptr;
};
std::atomic<bool> g_mixer_made{false};
Mixer& mixer() {
    static Mixer& m = *[] {
        Mixer* made = new Mixer;
        ios32_almix_new(&made->api, &made->render);
        g_mixer_made.store(true, std::memory_order_release);
        return made;
    }();
    return m;
}
Ios32AlmixApi* mix() { return mixer().api; }
// Whether the mixer has been made: a guest of the framework backend never makes it, and its teardown
// (Reset) is not to make a megabyte of mixer only to give nothing back to it.
bool mixerMade() { return g_mixer_made.load(std::memory_order_acquire); }
// A buffer's sound given back to the mixer, if it has one.
void giveBack(Ios32AlmixSound* sound) {
    if (sound) ios32_almix_sound_release(mix(), sound);
}
static_assert(IOS32_ALMIX_IDLE == 0 && IOS32_ALMIX_PLAYING == 1 && IOS32_ALMIX_PAUSED == 2 && IOS32_ALMIX_ENDED == 3,
              "Ios32AlmixMode has these numbers");

// This file is built without ARC -- the Makefile's -fno-objc-arc and the
// project's CLANG_ENABLE_OBJC_ARC = NO both say so -- so everything it makes
// with alloc is its own to release, and each is: the engine and its source
// node when the device is closed or the session reset. A buffer's sound is the
// mixer's, made at alBufferData and given back to it when the buffer is filled
// again or deleted, freed once the render side cannot reach it. It used to
// release nothing it made, and a guest that loads a screen's sounds and gives
// everything back at each change of screen grew by a screen's worth of sound
// each time, on this backend alone; m32run --aldiff measures that against the
// framework.
struct Buffer {
    // Its sound, the guest's samples as they were given, at their own rate:
    // the mixer's, given back when the buffer is filled again or deleted.
    // Null while there is nothing in it.
    Ios32AlmixSound* sound = nullptr;
    // As the guest gave them, which is what AL_FREQUENCY, AL_BITS, AL_CHANNELS
    // and AL_SIZE answer.
    int frequency = 0, size = 0, bits = 0, channels = 0;
    bool filled = false;
    // The guest's bytes a frame, and how many whole frames it gave: what the
    // offsets count in.
    int frameBytes() const { return channels * (bits / 8); }
    int64_t frames() const { return frameBytes() > 0 ? size / frameBytes() : 0; }
};

struct Context;

struct Source {
    // The context it was made in: a source is a name there and nowhere else.
    Context* context = nullptr;
    int state = kInitial;
    // AL_SOURCE_TYPE, kept rather than worked out: the framework answers
    // AL_STREAMING for a source whose every queueing failed, and
    // AL_UNDETERMINED once everything has been taken back.
    int type = kUndetermined;
    // The buffers the source holds, in order. A static source's one buffer
    // is a queue of one, as far as OpenAL's questions go: AL_BUFFERS_QUEUED
    // is 1 and alSourceUnqueueBuffers takes it back.
    std::deque<unsigned> queue;
    // The entry number of the queue's head: entries are numbered from the
    // first ever queued, so that taking buffers off the head does not
    // renumber the rest -- the mixer's voice counts them the same way.
    size_t head = 0;
    // The offsets. An offset set while the source was not playing -- on macOS
    // read back while it is initial and dropped by the next play; on iOS one
    // set while initial, kept for the next play, which starts from it -- and
    // where a source stands still (paused, or playing in a context that is not
    // current), in the queue's frames from its head, with the buffers
    // processed there: AL_BUFFERS_PROCESSED while it stands.
    int64_t pending = 0, frozen = 0;
    size_t played = 0;
    // iOS's alone (see "the offsets"): what an initial source reads -- 0, or
    // the whole queue once buffers were taken back from it with an offset
    // waiting, or once a play found the offset at the queue's very end. And on
    // both, whether it was stopped while paused, which leaves it reading where
    // it was paused and takes an offset its own way (see "the offsets").
    int64_t shown = 0;
    bool stopped_paused = false;
    // Whether a filled buffer has ever been queued on it: macOS's framework
    // queues a buffer never filled behind one, and refuses it before (-50).
    bool formatted = false;
    // Where its play started, in the queue's frames from its head: answered
    // until the mixer has taken the play up. 0 but on iOS, which starts a play
    // from an offset set before it.
    int64_t from = 0;
    // Its voice in the mixer while it plays or is paused (-1 otherwise), and
    // which play of it that is: what the voice says is this play's only once
    // it says this number -- until the mixer has taken the play up, the
    // source stands at its start.
    int voice = -1;
    uint64_t play = 0;
    // Whether its voice stands still because the source's context is not the
    // current one: the framework renders the current context and no other.
    bool held = false;
    // ALC_EXT_ASA's source properties, as set; see asaProperties.
    std::map<unsigned, uint32_t> asa;
    // The properties, read back as they were set. Kept as the guest gave
    // them; what is heard of them is worked out by heardOf, as the
    // framework's mixer hears them. AL_LOOPING is kept as the int it was set
    // to, which is what the framework reads back.
    int looping = 0, relative = 0;
    float pitch = 1.0f, gain = 1.0f, min_gain = 0.0f, max_gain = 1.0f;
    float max_distance = 1000.0f, rolloff = 1.0f, reference_distance = 1.0f;
    float cone_outer_gain = 0.0f, cone_inner = 360.0f, cone_outer = 360.0f;
    float position[3] = {0, 0, 0}, velocity[3] = {0, 0, 0}, direction[3] = {0, 0, 0};
    // What it was last heard as: its rate (the pitch and the Doppler shift)
    // and where it is heard from, -1 to 1, for m32run --aldiff.
    float rate = 1.0f, place = 0.0f;
};

struct Listener {
    // The gain set, which is read back, and the gain heard: the last one that
    // is a number. Both frameworks hand the listener's gain to their mixer in
    // decibels, and the mixer refuses NaN and infinity -- the gain before them
    // stays, heard so on macOS and logged so in the iOS simulator -- as it
    // refuses 0, which the bridge hands the framework as 1e-7 and the engine
    // takes as silence (see al_bridge.mm).
    float gain = 1.0f, heard = 1.0f;
    // A velocity may be NaN: both frameworks take one (see Listener3f), and
    // what is heard of it is no Doppler shift (dopplerOf).
    float position[3] = {0, 0, 0}, velocity[3] = {0, 0, 0};
    float orientation[6] = {0, 0, -1, 0, 1, 0};
};

// A context: its listener and the global state, each context's own -- the
// framework reads a listener set in one context as the default in another.
// The sources are in World::sources, each with its context.
struct Context {
    Listener listener;
    // ALC_EXT_ASA's listener properties, as set; see asaProperties.
    std::map<unsigned, uint32_t> asa;
    int distance_model = kInverseDistanceClamped;
    float doppler_factor = 1.0f, doppler_velocity = 1.0f, speed_of_sound = 343.3f;
    // The attribute list it was made with, as ALC_ALL_ATTRIBUTES reads it
    // back (see CreateContext): the pairs given, whether ALC_FREQUENCY is to
    // be added after them, and whether there was a list at all.
    std::vector<int> attributes;
    bool listed = false, add_rate = false;
};

// The first name a session gives a source or a buffer. One count names both,
// one after the other, and goes on across contexts and devices without ever
// giving a name again: an iPhone 5 on iOS 9.0.2 named them so, from 2400 (its
// first name of the cases' was 0xa7a, 2400 and the 282 names the cases before
// it made: tools/devprobe's fw.openal.names), and so do macOS 26.7's framework
// and the iOS 27.2 simulator's, from 2400. A source's name is never a
// buffer's, so a guest that hands one where the other is meant is told it is
// none -- the engine named each from 1, and a buffer's name was a source's.
// A session is a launch here (the launcher runs one guest after another in
// one process, and a device runs each app in a process of its own): Reset()
// starts the count again. The framework's count is the launcher's process's,
// and goes on from one session to the next.
constexpr unsigned kFirstName = 2400;

struct World {
    std::recursive_mutex lock;
    // The engine and its one source node, its own: the node every voice is
    // heard through, connected straight to the output (see connectSourceNode).
    AVAudioEngine* engine = nil;
    AVAudioSourceNode* node = nil;
    std::map<unsigned, Buffer> buffers;
    std::map<unsigned, Source> sources;
    // The next name a source or a buffer is given (see kFirstName).
    unsigned next_name = kFirstName;
    // AL's error and ALC's: two slots, so that neither question reads or
    // clears the other's answer. AL's is one for every context, as the
    // framework's is -- measured: an error raised in one context is the next
    // alGetError's in another.
    int error = kNoError;
    int alc_error = kNoError;
    // One device, and contexts of their own -- each its own object, so that a
    // guest that makes a second before destroying the first is told apart from
    // one making the first again. A source is its context's and a buffer the
    // process's, as the framework has them: a source asked about with another
    // context current is no source, a buffer a source of any context holds is
    // in use, and a buffer is made, filled, read and deleted with no context
    // or device at all (here, the guest's: see Reset).
    void* device = nullptr;
    std::set<Context*> contexts;
    Context* current = nullptr;
    // AL_EXT_SOURCE_NOTIFICATIONS: source, event, and who -- the guest's
    // procedure and data -- of each registration.
    std::set<std::tuple<unsigned, unsigned, uint64_t>> notifications;
    // The system's side. `wanted`: this file started the engine and has not
    // stopped it, so an engine found not running is one the system stopped.
    // `stalled`: the engine is to be started again -- sources stand where the
    // mixer last had them, waiting for it -- set wherever that is found,
    // whatever made it. `interrupted` and `background` are what the system
    // said -- an interruption begun and not ended, the app away -- and hold
    // revive() back, each the process's and kept across sessions. `awaiting`:
    // an interruption has ended without saying to resume, or the app was made
    // active over another app's audio, or an end's start was refused -- the
    // session waits for the guest to take it back, the app's next return, or
    // the engine's own retry of an end; the guest's, so a new session starts
    // without it. `activated` is when the guest last took its session back:
    // an interruption's beginning told before that and answered after it is
    // over. `held_until` is the host time before which a start nobody forced
    // is not tried: `start_hold` after one was refused, and after a stop was
    // found before the system's notice of it was answered. `reconfigured`: a
    // change of configuration has come since the engine last started, so a
    // start it refuses is tried once more with the source node connected
    // again to the hardware, until one is taken. `dead`: the media services
    // were reset and the old engine is not to be asked anything.
    // `retry_generation` and `retry_after` are the engine's own retry of a
    // refused start: the one queued, which a newer one or the beginning of an
    // interruption or the background makes stale, and how long the next
    // waits.
    bool wanted = false, stalled = false, interrupted = false, background = false;
    bool awaiting = false, reconfigured = false, dead = false, start_refused = false;
    // Which session this is -- Reset() starts the next -- and the one an
    // interruption's beginning was answered in with an engine to stop, or 0:
    // an end that does not say to resume makes that session await its guest,
    // and no other. The observers are the process's and an interruption
    // outlives a session, so an end may come after the guest it interrupted
    // has gone, and was charged to the next one, an OpenAL-only guest that
    // never takes its session left waiting at offset 0.
    uint64_t session = 1, interrupted_session = 0;
    double activated = 0, held_until = 0, start_hold = 0.5, retry_after = 0.5;
    uint64_t retry_generation = 0;
    // The observer of this engine's AVAudioEngineConfigurationChangeNotification,
    // its own, and which engine this is: each one made has a number, so a
    // notice for one released since is not taken for the one there now.
    id configuration_observer = nil;
    uint64_t engine_generation = 0;
    // For the teardown line. Counted rather than inferred, because "it ran"
    // and "it was asked to run and did nothing" look identical from outside.
    uint64_t buffers_filled = 0, frames_loaded = 0, plays = 0;
    uint64_t stalls = 0, revivals = 0;
    // Every play's number, from the first: see Source::play.
    uint64_t plays_begun = 0;
    // For m32run --alinterrupt: how many starts were tried, and of them how
    // many on a guest's thread rather than the engine's queue; how many of the
    // system's answers ran somewhere other than the engine's queue; and the
    // switch that makes a start be refused, as the system refuses one during
    // a call. Never set but by the probe.
    uint64_t starts_tried = 0, guest_starts_tried = 0, answers = 0, answers_elsewhere = 0;
    bool refuse_starts = false;
    void (*on_handed_back)() = nullptr;
    // The rate the hardware -- and so macOS's framework's mixer -- runs at,
    // read when an engine is made and after a change of configuration: that
    // resampler holds a source's rate to 0.01 to 8 times it over the buffer's.
    // And the rate the source node renders at, which the mixer is told. (Which
    // framework's law a source is heard and answered by is g_law's, above.)
    double hardware_rate = 0.0, output_rate = 0.0;
    // For m32run --almix: an engine made in AVAudioEngine's offline manual
    // rendering mode at this rate and this many frames a render at most, so
    // that what the host path makes of a script can be rendered silently and
    // read sample for sample (0: a real engine). Never set but by the probe.
    double manual_rate = 0.0;
    unsigned manual_frames = 0;
};

// Never destroyed: m32run returns from main, and a block the engine's queue
// still holds -- a retry -- may run after the statics' destructors, and would
// lock a mutex that is gone.
World& W() {
    static World& w = *new World;
    return w;
}

// What every entry point holds: this file's lock, and an autorelease pool.
// What AVFAudio hands back is autoreleased, and a guest thread that polls
// AL_SOURCE_STATE once a frame is under no pool that is ever drained.
struct Entry {
    std::lock_guard<std::recursive_mutex> held{W().lock};
    void* pool = objc_autoreleasePoolPush();
    ~Entry() { objc_autoreleasePoolPop(pool); }
};

// Only the first error is kept until it is asked for, as OpenAL keeps it.
void fail(int e) {
    World& w = W();
    if (w.error == kNoError) w.error = e;
}
void alcFail(int e) {
    World& w = W();
    if (w.alc_error == kNoError) w.alc_error = e;
}

// Whether there is a context for an AL call to act in. Without one the call
// does nothing, and says so the way the framework does: a call about a source
// one way, alGenSources, alDeleteSources and the listener's and the global
// calls another (one and the same on macOS; see Rules).
enum class Asks { kSource, kOther };
bool live(Asks asks = Asks::kOther) {
    if (W().current) return true;
    fail(asks == Asks::kSource ? law().no_context_source : law().no_context_other);
    return false;
}

// The same IOS32_ALTRACE switch al_bridge.mm reads.
bool traceOn() {
    static const bool on = getenv("IOS32_ALTRACE") != nullptr;
    return on;
}

// The current context's listener gain, which is the mixer's master gain. With
// no context current nothing is heard -- every source's voice is held, as the
// framework renders the current context and no other -- and the gain is left
// as it was; before any context has been current, unity. Silent at the mixer
// for a crawl, sources and all still mixed (see audio_mute.h). A gain above
// one is heard louder, as on the framework.
float mixerVolume() {
    if (ios32::guestAudioMuted()) return 0.0f;
    const World& w = W();
    return w.current ? w.current->listener.heard : 1.0f;
}
void tellVolume() { ios32_almix_master(mix(), mixerVolume()); }

// The current context, for a call live() has let through.
Context& cur() { return *W().current; }

// Host seconds, for the holds and the retries.
double hostNow() { return [AVAudioTime secondsForHostTime:mach_absolute_time()]; }

void queueSystem(SystemEvent event, uint64_t seen, double when);
dispatch_queue_t systemQueue();
bool onTheSystemQueue();
void observeTheSystem();
void connectSourceNode(bool again);

// The rate the hardware runs at, which is the rate the framework's mixer
// renders at -- 48 kHz on the Mac measured, where its output capturer hands
// back frames at that rate whatever it is asked for -- and so what its
// resampler's range is reckoned from (see heardOf).
void readHardwareRate() {
    World& w = W();
    double r = w.manual_rate;
    if (!(r > 0) && w.engine) r = [w.engine.outputNode outputFormatForBus:0].sampleRate;
    w.hardware_rate = r > 0 ? r : kRate;
}

// Whether the mixer is being rendered: the engine runs (in the offline mode
// the probe uses, it runs, and renders when the probe asks).
bool rendering() {
    const World& w = W();
    return w.engine && w.engine.isRunning;
}

// After telling the mixer something: taken up at its next render if the
// engine renders, and here, now, if it does not -- a source played, seeked,
// paused or stopped while the system holds the engine stands where that put
// it, as the framework's would -- and what the render side is done with
// given back.
void handed() {
    if (rendering()) ios32_almix_collect(mix());
    else ios32_almix_pump(mix());
}

// The engine, made when first needed and not started, with its one source
// node connected to its output.
bool ensureEngine() {
    World& w = W();
    if (!w.engine) {
        w.engine = [[AVAudioEngine alloc] init];
        if (w.manual_rate > 0) {
            AVAudioFormat* f = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:w.manual_rate channels:2];
            NSError* err = nil;
            if (![w.engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
                                               format:f
                                    maximumFrameCount:w.manual_frames
                                                error:&err])
                NSLog(@"ios32: the audio engine would not render offline (%@); see al_engine.mm", err.localizedDescription);
            [f release];
        }
        readHardwareRate();
        connectSourceNode(false);
        tellVolume();
        // A change of route or format stops the engine and posts this, on an
        // internal queue of AVFAudio's that must not be held -- Apple's
        // header warns that tearing the engine down from it can deadlock --
        // so the observer only queues the answer (see the system's side). It
        // names the engine it was told about by its number: one released
        // since, by a session's end or a reset, is not the one asked about.
        const uint64_t seen = ++w.engine_generation;
        w.configuration_observer = [[[NSNotificationCenter defaultCenter]
            addObserverForName:AVAudioEngineConfigurationChangeNotification
                        object:w.engine
                         queue:nil
                    usingBlock:^(NSNotification*) {
                      queueSystem(SystemEvent::kConfigurationChanged, seen, hostNow());
                    }] retain];
        observeTheSystem();
    }
    return w.engine && w.node;
}

bool revive(bool forced = false);

// Starts the engine if it is not already running. Deferred to the first sound
// rather than done at alcOpenDevice: a guest that opens a device and never
// plays anything should not take an audio route away from whatever else is
// making noise. An engine found stopped under the sources is noticed on the
// way (see revive()).
bool ensureRunning() { return ensureEngine() && revive(); }

// One start, said if it is refused.
bool tryStart() {
    World& w = W();
    if (w.refuse_starts) return false;
    NSError* err = nil;
    if ([w.engine startAndReturnError:&err]) return true;
    static std::atomic<int> said{0};
    if (said.fetch_add(1) < 4)
        NSLog(@"ios32: the audio engine would not start (%@); see al_engine.mm", err.localizedDescription);
    return false;
}

// The engine started. After a change of configuration, until a start is
// taken, a refused one is tried once more with the source node connected
// again to the hardware's format (see connectSourceNode). A refusal holds back
// the next start nobody forced for `start_hold`, half a second: a guest that
// calls alcProcessContext once a frame, or plays a sound, would otherwise ask
// the audio server sixty times a second for what it has just refused. A start
// taken sets the engine's own retry back to its first wait.
bool startEngine() {
    World& w = W();
    ++w.starts_tried;
    if (!onTheSystemQueue()) ++w.guest_starts_tried;
    bool started = tryStart();
    if (!started && w.reconfigured) {
        connectSourceNode(true);
        started = tryStart();
    }
    w.start_refused = !started;
    if (!started) {
        w.held_until = hostNow() + w.start_hold;
        return false;
    }
    w.reconfigured = false;
    w.retry_after = w.start_hold;
    // A start after a change of route may run at another rate: a source's
    // range is reckoned from it the next time its heard values are worked out.
    readHardwareRate();
    if (traceOn()) {
#if TARGET_OS_IPHONE
        // The session is the other half of "did it start": an engine can be
        // running and still render nothing if what it has to share the route
        // with will not have it.
        AVAudioSession* ses = [AVAudioSession sharedInstance];
        NSLog(@"ios32: altrace engine started, running %d, session %@ rate %g out %ld, IO %g s",
              (int)w.engine.isRunning, ses.category, ses.sampleRate, (long)ses.outputNumberOfChannels,
              ses.IOBufferDuration);
#else
        NSLog(@"ios32: altrace engine started, running %d, rendering at %g Hz", (int)w.engine.isRunning,
              w.output_rate);
#endif
    }
    return true;
}

struct Format {
    bool known = false;
    int channels = 0, bits = 0;
};
// The four formats the AL_FORMAT_ enums name, and the two float ones macOS's
// OpenAL takes as well (iOS's refuses them, and names no AL_EXT_float32).
// Anything else -- AL_FORMAT_IMA4 among them, which today's framework refuses
// too -- is AL_INVALID_VALUE.
Format formatOf(int format) {
    Format f;
    f.known = true;
    switch (format) {
        case kFormatMono8: f.channels = 1; f.bits = 8; break;
        case kFormatMono16: f.channels = 1; f.bits = 16; break;
        case kFormatStereo8: f.channels = 2; f.bits = 8; break;
        case kFormatStereo16: f.channels = 2; f.bits = 16; break;
        case kFormatMonoFloat32: f.channels = 1; f.bits = 32; f.known = law().float_formats; break;
        case kFormatStereoFloat32: f.channels = 2; f.bits = 32; f.known = law().float_formats; break;
        default: f.known = false; break;
    }
    return f;
}

// The guest's PCM as the mixer keeps it: its own samples at its own rate,
// copied, eight-bit, sixteen-bit or float as they came -- the whole of
// alBufferData, a quarter of a microsecond for a small buffer and three for a
// second of stereo (the framework's: 0.1 to 3; the AVAudioConverter this
// replaced: 22 to 80). The mixer widens and resamples as it reads. A rate of
// zero or less is taken -- the framework takes it and reads it back -- and
// leaves nothing that can be heard; so does a size under one frame.
Ios32AlmixSound* makeSound(const void* data, const Format& f, int size, int freq) {
    W().frames_loaded += size / (f.channels * (f.bits / 8));
    return ios32_almix_sound_new(f.bits / 8, f.channels, static_cast<const uint8_t*>(data), size, freq > 0);
}

// A source of the current context's. One made in another context is no
// source here -- the no-source error, as the framework answers it.
Source* findSource(unsigned name) {
    World& w = W();
    auto it = w.sources.find(name);
    if (it == w.sources.end() || it->second.context != w.current) {
        fail(law().no_source);
        return nullptr;
    }
    return &it->second;
}

// Whether any source holds the buffer, attached or queued. Such a buffer is
// neither deleted nor filled again: the framework answers AL_INVALID_OPERATION
// for either, whatever the source's state, until the source lets it go.
bool inUse(unsigned buffer) {
    for (const auto& [name, s] : W().sources)
        for (unsigned b : s.queue)
            if (b == buffer) return true;
    return false;
}

// A source's notification registrations, gone with it: the framework takes
// the same registration again once the source has been deleted.
void forgetNotifications(unsigned name) {
    auto& n = W().notifications;
    for (auto it = n.begin(); it != n.end();) it = std::get<0>(*it) == name ? n.erase(it) : std::next(it);
}

// The source's voice let go: it falls silent over the mixer's fade, 10.7 ms
// (512 frames at 48 kHz, as the framework's does) -- so that a stop, a rewind,
// a delete or a context destroyed mid-sound does not click -- and is free once
// it has.
void letGo(Source& s) {
    if (s.voice < 0) return;
    ios32_almix_release(mix(), static_cast<uint32_t>(s.voice));
    s.voice = -1;
    handed();
}

// Silent, its voice let go and its count of processed buffers cleared: before
// a play from the start, a stop or a rewind.
void quiet(Source& s) {
    letGo(s);
    s.played = 0;
    s.held = false;
}

// A source that cannot be heard -- the engine will not start, for no reason
// the system gave -- is played at once: stopped, with every buffer processed,
// as a stopped source counts them. A source that said AL_PLAYING for ever
// would hold up a guest waiting for its end.
void stopAtOnce(Source& s) {
    quiet(s);
    s.state = kStopped;
}

// Whether the process has made a buffer, and the null buffer's properties:
// the framework's null buffer is a buffer like any other once the process has
// made one -- alBufferData fills it, and its getters answer what it was
// filled with -- and none before (see nullBuffer). Both are the process's, as
// the framework's are: a device closed and opened again undoes neither. The
// next guest is a new process on a device, so Reset() clears both. The null
// buffer is never heard: AL_BUFFER 0 is no buffer.
std::atomic<bool> g_buffer_made{false};
Buffer g_null_buffer;  // under Entry

// A buffer by its name -- the null buffer included, which a queue may hold
// once it has been filled (see SourceQueueBuffers): its length counts in the
// offsets, but its sound is never heard -- played from a queue it is gone at
// once, counted processed (measured: 0.5 s of it ahead of 0.1 s of another,
// the other alone heard and the source stopped 0.25 s in, both processed and
// the offset 0.6 s), so the mixer is handed no sound for it (soundOf), an
// entry it passes over at once.
const Buffer* bufferOf(unsigned buffer) {
    if (!buffer) return &g_null_buffer;
    auto it = W().buffers.find(buffer);
    return it == W().buffers.end() ? nullptr : &it->second;
}
const Ios32AlmixSound* soundOf(unsigned buffer) {
    const Buffer* b = buffer ? bufferOf(buffer) : nullptr;
    return b ? b->sound : nullptr;
}
int64_t framesOf(unsigned buffer) {
    const Buffer* b = bufferOf(buffer);
    return b ? b->frames() : 0;
}

// The source's queue as the mixer is handed it: each buffer's sound, or none
// for one nothing of is heard.
std::vector<const Ios32AlmixSound*> entriesOf(const Source& s) {
    std::vector<const Ios32AlmixSound*> e;
    e.reserve(s.queue.size());
    for (unsigned b : s.queue) e.push_back(soundOf(b));
    return e;
}

// The source's voice told its queue as it now stands: buffers queued while it
// plays or is paused, or taken back from its head.
void sendQueue(const Source& s) {
    if (s.voice < 0) return;
    const std::vector<const Ios32AlmixSound*> e = entriesOf(s);
    ios32_almix_queue(mix(), static_cast<uint32_t>(s.voice), e.data(), e.size(), s.head);
    handed();
}

// ---- the offsets
//
// AL_SEC_OFFSET, AL_SAMPLE_OFFSET and AL_BYTE_OFFSET, as the framework answers
// them (measured on macOS 26.7 with m32run --aldiff; see docs/audio.md):
//
//   initial   0, or an offset set since, read back as set
//   playing   where the mixer has got to, in steps of one of its periods
//   paused    where it was paused
//   stopped   the whole queue -- every buffer of a stopped source is processed
//
// counted from the head of the queue as it stands, processed buffers
// included, in the first buffer's frames, seconds or bytes -- but a source
// stopped while paused reads where it was paused. An offset set while the
// source plays seeks; set while it is initial or paused it makes the source
// initial and is read back, and the next play starts from the beginning all
// the same. Past what is left unprocessed, in whole frames, is
// AL_INVALID_VALUE. On a stopped source an AL_SEC_OFFSET of one second or
// more is AL_INVALID_VALUE and the source stays stopped, whatever the length
// of its queue, and a smaller one makes it initial and is not kept (it reads
// 0), as does any byte offset, past the queue too; a sample offset makes it
// initial, kept within the queue and refused past it, which leaves it
// initial at 0. One stopped while paused
// takes any offset within the whole queue, seconds too -- initial, kept and
// read back -- and past the queue refuses it and is left initial at 0 (a
// paused source refused stays paused). Measured with a program of its own:
// stopped anywhere, played out, stopped while paused, past the end and short
// of it.
//
// iOS's framework answers otherwise wherever the source is not playing
// (measured in the iOS 27.2 simulator, one question a launch, every buffer
// silence; offset_waits_for_play) -- the second a stopped source refuses and
// a paused source stopped excepted, which are macOS's:
//
//   initial   any offset taken without a word and read back as 0; the next
//             play starts from it -- the play after that from the start -- or
//             from the start if it is past the queue's end, and one at the very
//             end is no play at all (-1, the source initial, reading the end);
//             a rewind or a stop forgets it, AL_BUFFER and a queue or unqueue
//             do not (taken back, the buffers before it read as the whole
//             queue left, and it is kept, in frames from the new head)
//   paused    any offset taken without a word and kept nowhere: the source
//             stays paused where it was, and resumes from there
//   stopped   an offset is taken without a word and kept nowhere -- the
//             source stays stopped and the next play starts from the start --
//             but for an AL_SEC_OFFSET of one second or more, which is
//             AL_INVALID_VALUE, unless it was stopped while paused
//
// and a play from an offset reads it at once, the buffers before it
// processed, before the mixer has taken the play up.
//
// Where the mixer has got to is what its voice says: the entry it is on and
// the frame in it, exactly, as of its last render -- so it moves once a
// render, as the framework's does, and a seek, a play or a pause is read only
// once the mixer has taken it up at its next render, which is how the
// framework answers too: the old offset until its mixer takes a seek up, the
// buffers the seek passed not yet processed.
//
// What a guest that keeps its music to a clock is told by these is when to
// place what it draws, and it seeks its music whenever the answer disagrees
// with its clock: a guest that reads the sample offset of two playing sources
// every frame and is told 0 sets them every frame.

// The head of the queue's frames, for the units.
const Buffer* firstOf(const Source& s) {
    return s.queue.empty() ? nullptr : bufferOf(s.queue.front());
}

// The first buffer with something in it -- the null buffer once filled
// counts -- or the head if none has: what a source is heard at, its rate and
// its channels, and what its offsets count in while it plays. A buffer never
// filled, which iOS's framework queues anywhere and macOS's behind a filled
// one, has no rate of its own. Measured in the iOS 27.2 simulator: one never
// filled ahead of 0.5 s at 22050 Hz plays out in 0.51 s and reads 0.0961 s,
// 2119 samples and 4238 bytes 0.1 s into the play -- the sound's own rate and
// frames. Initial or stopped, it reads in the never-filled buffer's units:
// NaN or infinite seconds and 0 bytes, which this does not copy (firstOf's 0).
const Buffer* firstFilledOf(const Source& s) {
    for (unsigned b : s.queue)
        if (const Buffer* x = bufferOf(b); x && x->filled) return x;
    return firstOf(s);
}

// The buffer the offsets count in: firstFilledOf's while the source plays or
// is paused, the head's otherwise.
const Buffer* unitsOf(const Source& s) {
    return s.state == kPlaying || s.state == kPaused ? firstFilledOf(s) : firstOf(s);
}

// The queue's frames from its head, of every buffer, or of those not yet
// processed.
int64_t queueFrames(const Source& s, size_t from = 0) {
    int64_t n = 0;
    for (size_t i = from; i < s.queue.size(); ++i) n += framesOf(s.queue[i]);
    return n;
}

// Frames in the unit asked for, as a double: what alGetSourcef answers, and
// alGetSourcei after it is cut to an integer.
double inUnits(const Source& s, int param, int64_t frames) {
    const Buffer* b = unitsOf(s);
    if (!b) return 0.0;
    switch (param) {
        case kSampleOffset: return (double)frames;
        case kByteOffset: return (double)frames * b->frameBytes();
        default: return b->frequency > 0 ? (double)frames / b->frequency : 0.0;
    }
}

// An offset given in the unit asked for, in frames: cut down to a whole frame,
// and a NaN taken for zero, as the framework takes them.
int64_t toFrames(const Source& s, int param, double v) {
    const Buffer* b = unitsOf(s);
    if (!b || !(v > 0.0)) return 0;
    double f;
    switch (param) {
        case kSampleOffset: f = std::floor(v); break;
        case kByteOffset: f = b->frameBytes() > 0 ? std::floor(std::floor(v) / b->frameBytes()) : 0.0; break;
        default: f = std::floor(v * b->frequency); break;
    }
    // Far past any queue, and past what an integer holds.
    return f >= 9.0e18 ? INT64_MAX : (int64_t)f;
}

// What the source's voice last said, if it is this play's: false for a source
// with no voice, and while the mixer has not yet taken the play up.
bool said(const Source& s, Ios32AlmixVoice* v) {
    return s.voice >= 0 && ios32_almix_read(mix(), static_cast<uint32_t>(s.voice), v) && v->play == s.play;
}

// The queue's frames from its head to entry `entry` (numbered as the queue
// is) and its frame `frame`: the whole buffers before it, and the frame,
// never past its buffer's end.
int64_t placeOf(const Source& s, uint64_t entry, uint64_t frame) {
    if (entry < s.head) return 0;
    const size_t k = (size_t)std::min<uint64_t>(entry - s.head, s.queue.size());
    int64_t at = 0;
    for (size_t i = 0; i < k; ++i) at += framesOf(s.queue[i]);
    if (k < s.queue.size()) at += std::min<int64_t>((int64_t)frame, framesOf(s.queue[k]));
    return at;
}

// Where a playing source has got to: where the mixer has it -- or, until the
// mixer has taken the play up, where the play started.
int64_t playingPosition(const Source& s) {
    Ios32AlmixVoice v;
    return said(s, &v) ? placeOf(s, v.entry, v.frame) : s.from;
}

// Whether the source stands still where it is kept: paused, or playing in a
// context that is not current.
bool standing(const Source& s) {
    return s.state == kPaused || (s.state == kPlaying && s.held);
}

// The offset as the source's state has it.
int64_t position(const Source& s) {
    switch (s.state) {
        case kInitial: return law().offset_waits_for_play ? s.shown : s.pending;
        case kStopped: return s.stopped_paused ? s.frozen : queueFrames(s);
        default: return standing(s) ? s.frozen : playingPosition(s);
    }
}

// The source stood where the mixer has it now -- for a pause, or its
// context's going out: where it is kept, and its processed buffers, and its
// voice told to fall silent and stand there. Silent over the mixer's ramp, and
// standing at the place answered, whatever it played meanwhile: the place is
// the voice's as of its last render, which is where the mixer takes the pause
// up from.
std::pair<uint64_t, int64_t> entryOf(const Source& s, int64_t target);
void stand(Source& s) {
    Ios32AlmixVoice v;
    uint64_t entry = s.head, frame = 0;
    if (said(s, &v)) {
        entry = v.entry;
        frame = v.frame;
    } else if (s.from > 0) {
        // Not taken up yet: where the play started (on iOS, from an offset).
        const auto [e, f] = entryOf(s, s.from);
        entry = e;
        frame = (uint64_t)f;
    }
    s.frozen = placeOf(s, entry, frame);
    s.played = s.type == kStreaming && entry >= s.head ? (size_t)std::min<uint64_t>(entry - s.head, s.queue.size()) : 0;
    if (s.voice < 0) return;
    ios32_almix_pause(mix(), static_cast<uint32_t>(s.voice), entry, frame);
    handed();
}

// ---- what is heard
//
// What the framework makes heard of a source -- macOS's, measured through its
// output capturer on macOS 26.7 with the process inaudible (m32run --alsound,
// and the standalone programs docs/audio.md names under "What the framework
// makes heard"); iOS's differs where the table under iosLaw() says, and is the
// same elsewhere:
//
//   - a mono buffer is panned by equal power from its azimuth in the
//     listener's frame and nothing else: right is at x up, a source relative
//     to the listener is the same offset from it in the world's axes, its
//     direction too (a listener turned does not take it along: relative
//     (1, 0, 0) is heard ahead of a listener facing +x, and a cone pointed at
//     the listener in the world's axes is heard whole), elevation is not
//     heard, behind is folded to the front, and the azimuth reaches a side at
//     90 degrees (iOS: 45); ahead, each side is at -3 dB;
//   - a stereo buffer is not placed at all: no pan, no distance, no cone, no
//     Doppler shift -- its pitch alone;
//   - the source's gain is held to one at most, and AL_MIN_GAIN and AL_MAX_GAIN
//     change nothing; the listener's is the mixer's volume, and a listener
//     gain of two is heard twice as loud;
//   - the distance is held between the reference and the maximum distance
//     whatever the model, so a model and its clamped one are heard alike, and
//     the linear ones take no rolloff (distanceGain);
//   - the cone is the specification's, in gain, between half the inner and half
//     the outer angle (coneGain);
//   - the pitch and the Doppler shift, which is the specification's, are one
//     rate, held to 0.01 to 8 times the mixer's rate over the buffer's: a pitch
//     of 0 plays at a hundredth of the mixer's rate, and one of 10 of a
//     44.1 kHz sound at 8.7 (dopplerOf, heardOf).
//
// The rate is the step the mixer reads a source's buffers at, and the place
// and the loudness are the two gains it adds the source into the two sides
// at: a mono source's the equal-power pan's (and on iOS the near field's), a
// stereo source's each side at its gain. A position, gain or pitch that
// changes is two words stored for the source's voice, which the mixer ramps
// to over 3 ms.

// Which framework's law: Apple's OpenAL on macOS renders through the old 3D
// mixer (kAudioUnitSubType_3DMixer, which iOS does not have) and on iOS
// through the spatial mixer (kAudioUnitSubType_SpatialMixer, the iPhone's 3D
// mixer embedded renamed), and the two are not heard alike. macOS's is
// measured through its output capturer (m32run --alsound); iOS's in the iOS
// 27.2 simulator without a sound -- every AudioUnit call the framework makes
// logged by an interposer, with all-zero buffers, and the spatial mixer then
// configured as logged and rendered offline -- and --alsound holds this
// file's iOS arithmetic, chosen on a Mac with alengine::SetIOSLawForTesting,
// to the same unit configured the same way. Where they differ (docs/audio.md,
// "What iOS's framework makes heard"):
//
//                        macOS (old 3D mixer)          iOS (spatial mixer)
//   hard to a side at    90 degrees of azimuth         45 degrees
//   straight up / down   the middle                    hard left / the middle
//   inside the reference fully panned                  drawn to the middle
//   linear model         1 - (d'-ref)/(max-ref), to 0  the mixer's: down to gmax
//   exponent model       (d'/ref)^-rolloff             (d'/ref)^-k, k from gmax
//   AL_MIN/MAX_GAIN      not applied                   applied, stereo too
//   rate                 0.01 to 8 x mixer/buffer      0.1 to 10, whatever the rates
//
// Whether a source is heard by iOS's: iosLaw(), at the top of this file -- the
// platform's, unless the probe chose -- which decides what is answered too
// (see "the two frameworks' answers" below).

// Where a source reaches hard left or right, in degrees of azimuth: where the
// framework's mixer puts it with equal-power panning -- the old 3D mixer at 90
// degrees, the spatial mixer at 45, each rendered offline here, and each what
// its framework was heard (macOS) or logged (iOS) to make of an azimuth.
constexpr float kPanSpanMac = 90.0f, kPanSpanIOS = 45.0f;

float lengthOf(const float v[3]) { return std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]); }
float dotOf(const float a[3], const float b[3]) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }

// How much quieter for being `d` away, by the source's context's model, as
// the framework hears it: the distance held to [reference, maximum] for every
// model, clamped or not (measured: the unclamped ones are held too, below the
// reference and beyond the maximum), and the linear ones without the rolloff
// (measured with rolloffs of 0.5 and 2: 1 - (d - ref) / (max - ref)). These are
// what it renders once a source's distance properties are its own; while all
// three are the defaults, macOS's framework leaves its mixer's own curve in
// place -- a power law of 7.8 dB a doubling for a context that has never
// changed its model, nothing or a gain of up to +11.5 dB after other models,
// depending on what its pooled mixer buses were last told -- and iOS's mixer's
// own default is the inverse curve, which is the formula. See docs/audio.md.
//
// And the degenerate ones, measured the same way: a reference distance of 0
// is nothing quieter for the inverse and exponent models (the formula would be
// silence and a division by zero) while the linear ones go on, from 0; a
// maximum at or under the reference is nothing quieter for every model; and a
// rolloff of 0 is nothing quieter for every model, the linear ones too, which
// otherwise take no rolloff.
//
// NaN, which the framework takes without a word (m32run --aldiff): a NaN
// reference or maximum distance is silence -- the distance held to them is no
// number -- and a NaN rolloff nothing quieter, for every model (heard so for
// the inverse, linear and exponent ones); NaN here is silence to the caller.
float distanceGain(const Source& s, const Context& c, float d) {
    const float ref = s.reference_distance, top = s.max_distance;
    if (c.distance_model >= kInverseDistance && c.distance_model <= kExponentDistanceClamped &&
        (std::isnan(ref) || std::isnan(top)))
        return NAN;
    const float at = std::min(std::max(d, ref), top);
    float g = 1.0f;
    switch (c.distance_model) {
        case kInverseDistance:
        case kInverseDistanceClamped: {
            const float den = ref + s.rolloff * (at - ref);
            if (ref > 0.0f && den > 0.0f) g = ref / den;
            break;
        }
        case kLinearDistance:
        case kLinearDistanceClamped:
            // No rolloff -- but one of 0, or NaN, is nothing quieter (heard).
            if (top > ref && s.rolloff != 0.0f && !std::isnan(s.rolloff)) g = 1.0f - (at - ref) / (top - ref);
            break;
        case kExponentDistance:
        case kExponentDistanceClamped:
            if (ref > 0.0f && at > 0.0f) g = std::pow(at / ref, -s.rolloff);
            break;
        default:  // AL_NONE
            break;
    }
    return std::isfinite(g) ? std::max(0.0f, std::min(1.0f, g)) : 1.0f;
}

// The same on iOS, where the framework hands the spatial mixer the source's
// reference and maximum distance and an attenuation at the maximum, A -- the
// inverse formula's there, 20 log10((ref + rolloff (max - ref)) / ref), for
// every model, so the rolloff reaches the mixer only through it -- and the
// model's curve, and the mixer works the gain out (logged, then rendered
// offline): with d' the distance held to [ref, min(max, 10000)], A held to 120
// dB and gmax = 10^(-A/20),
//
//   inverse      ref / (ref + r' (d' - ref)),  r' = (1/gmax - 1) ref / (max - ref)
//                (the specification's formula while A is under 120 dB)
//   linear       1 - (1 - gmax) (d' - ref) / (max - ref)   (ending at gmax, not 0)
//   exponent     (d' / ref)^-k,  k = A / (20 log10(max / ref))
//
// and nothing quieter for AL_NONE (the framework hands the mixer the reference
// distance), a maximum at or under the reference, a reference or a rolloff of
// 0 or under, or a NaN reference, rolloff or maximum (the framework hands the
// mixer an A of 0 for those, logged, and an infinite maximum is nothing
// quieter too, rendered offline). A maximum of FLT_MAX is an A of 770 dB held
// to 120: nothing quieter at any distance a game uses. A distance past what a
// float holds is the maximum, as the mixer holds its distance to 10000.
float distanceGainIOS(const Source& s, const Context& c, float d) {
    const int m = c.distance_model;
    const float ref = s.reference_distance, top = s.max_distance, roll = s.rolloff;
    if (m < kInverseDistance || m > kExponentDistanceClamped) return 1.0f;
    if (!(ref > 0.0f) || !(top > ref) || !(roll > 0.0f) || std::isinf(top)) return 1.0f;
    const double atten = std::min(120.0, 20.0 * std::log10((ref + (double)roll * ((double)top - ref)) / ref));
    const double gmax = std::pow(10.0, -atten / 20.0);
    const double at = std::isfinite(d) ? std::min(std::min(std::max((double)d, (double)ref), (double)top), 10000.0)
                                       : std::min((double)top, 10000.0);
    double g = 1.0;
    if (m == kInverseDistance || m == kInverseDistanceClamped)
        g = ref / (ref + (1.0 / gmax - 1.0) * ref / ((double)top - ref) * (at - ref));
    else if (m == kLinearDistance || m == kLinearDistanceClamped)
        g = 1.0 - (1.0 - gmax) * (at - ref) / ((double)top - ref);
    else
        g = std::pow(at / ref, -atten / (20.0 * std::log10((double)top / ref)));
    return std::isfinite(g) ? (float)std::max(0.0, std::min(1.0, g)) : 1.0f;
}

// How much quieter for facing away: `to` runs from the source to the
// listener. Full inside half the inner angle, the outer gain outside half the
// outer, and between them the gain in a straight line -- measured with a cone
// of 60 and 120 and an outer gain of 0.25: 0.625 at 45 degrees. No direction
// is no cone. A NaN angle is the specification's comparisons made with it, as
// the framework makes them (heard): a NaN outer angle is whole inside half the
// inner and silence outside it, a NaN inner one the outer gain outside half
// the outer and silence inside it -- NaN here, which the caller makes silence.
float coneGain(const Source& s, const float to[3]) {
    const float dl = lengthOf(s.direction), tl = lengthOf(to);
    if (!(dl > 0.0f) || !(tl > 0.0f) || !std::isfinite(dl * tl)) return 1.0f;
    const float c = std::max(-1.0f, std::min(1.0f, dotOf(s.direction, to) / (dl * tl)));
    const float angle = std::acos(c) * 180.0f / (float)M_PI;
    const float inner = s.cone_inner / 2.0f, outer = s.cone_outer / 2.0f;
    if (angle <= inner) return 1.0f;
    if (angle >= outer) return s.cone_outer_gain;
    return 1.0f + (s.cone_outer_gain - 1.0f) * (angle - inner) / (outer - inner);
}

// The Doppler shift, the specification's: each velocity's part along the line
// from the source to the listener (`to`), held to the speed of sound over the
// factor, and (SS - DF * vls) / (SS - DF * vss) -- measured, a source closing
// at a tenth of the speed of sound is heard at 1/0.9, a listener closing at
// 1.1, a factor of 2 doubles the velocities, and the shift is held to 16 by
// the caller (heardOf), so one closing at or faster than sound is 16 times
// its pitch. AL_DOPPLER_VELOCITY changes nothing.
//
// The listener's velocity counts for a source relative to the listener too:
// measured, such a source ten ahead and still is heard at 1.1 with the
// listener closing on it at a tenth of the speed of sound and at 0.9 going
// away, as an absolute one is. Anything not finite -- a position or a velocity
// past what a float holds, or a length that overflows, and a NaN Doppler
// factor or speed of sound, which the framework takes and hears as no shift --
// is no shift at all; and so is a listener's velocity of NaN, which both
// frameworks take (see Listener3f) and which is inferred, not heard, to be no
// shift there as a NaN Doppler factor is. Infinite is a source closing at or faster than sound:
// the source's velocity before it is held is what is compared, since the
// speed less the factor times the speed over the factor is not always 0 in
// floats (3e-5 for a factor of 5.1, which would be a shift of millions --
// held to 16 all the same, now that the framework is known to hold it there).
float dopplerOf(const Source& s, const Context& c, const float to[3]) {
    const float n = lengthOf(to);
    if (!(n > 0.0f) || !(c.doppler_factor > 0.0f) || !std::isfinite(c.doppler_factor) ||
        !(c.speed_of_sound > 0.0f) || !std::isfinite(c.speed_of_sound))
        return 1.0f;
    const float top = c.speed_of_sound / c.doppler_factor;
    const float vls = std::min(dotOf(c.listener.velocity, to) / n, top);
    const float toward = dotOf(s.velocity, to) / n;
    if (!std::isfinite(vls) || !std::isfinite(toward)) return 1.0f;
    if (toward >= top) return INFINITY;
    const float num = c.speed_of_sound - c.doppler_factor * vls;
    const float den = c.speed_of_sound - c.doppler_factor * toward;
    if (!(den > 0.0f)) return INFINITY;
    return std::isfinite(num / den) ? std::max(0.0f, num / den) : 1.0f;
}


// What a source is heard as: each side's gain (the listener's apart: that is
// the mixer's master gain), the rate -- the pitch and the Doppler shift, held
// to the law's range -- its first buffer's rate, which the mixer reads it at,
// and where it is heard from, -1 to 1.
struct Heard {
    float left = 1.0f, right = 1.0f, rate = 1.0f, own = (float)kRate, place = 0.0f;
};

Heard heardOf(const Source& s) {
    static const Context none;
    const Context& c = s.context ? *s.context : none;
    const Listener& l = c.listener;
    const Buffer* b = firstFilledOf(s);
    Heard h;
    // The gain held to one; a NaN one is silence, as the framework hears it
    // (and as iOS's sets no gain for it, as for a gain of 0).
    float volume = std::isnan(s.gain) ? 0.0f : std::max(0.0f, std::min(1.0f, s.gain));
    float d[3], to[3];
    for (int i = 0; i < 3; ++i) {
        d[i] = s.relative ? s.position[i] : s.position[i] - l.position[i];
        to[i] = -d[i];
    }
    // A stereo sound is heard as it is, but for its gain and its pitch: no
    // place, no distance, no cone and no Doppler shift (measured: closing at
    // a tenth of the speed of sound, a stereo sound is heard at its own
    // frequency, a mono one at 1/0.9 of it).
    const bool stereo = b && b->channels == 2;
    const bool ios = iosLaw();
    const double mixer = W().hardware_rate > 0 ? W().hardware_rate : kRate;
    const double own = b && b->frequency > 0 ? b->frequency : kRate;
    h.own = (float)own;
    // The rate's range. macOS's framework holds it to 0.01 to 8 times its
    // mixer's rate over the buffer's -- a step of 0.01 to 8 frames of the
    // buffer a frame of the mixer -- and iOS's hands the spatial mixer the
    // pitch times the Doppler shift -- 16 for a source closing at or past the
    // speed of sound -- and the mixer holds it to 0.1 to 10 whatever the rates
    // (logged and rendered offline). The engine's mixer reads a buffer at any
    // step from a thousandth of a frame to 32, so each law's range is heard
    // whole: a pitch of 0 on a Mac at a hundredth of the mixer's rate, as the
    // framework plays it (the varispeed this replaced went no slower than
    // 1/32).
    const float lo = ios ? 0.1f : (float)(0.01 * mixer / own);
    const float hi = ios ? 10.0f : (float)(8.0 * mixer / own);
    float shift = stereo ? 1.0f : dopplerOf(s, c, to);
    // The framework holds the shift to 16 -- logged in the iOS simulator: a
    // source closing at 0.9 of the speed of sound is handed on at 10 times its
    // pitch, at 0.9375 to 1.01 of it at 16 times, at a Doppler factor of 5.1
    // as at 1; and heard on macOS: a pitch of 0.1 closing at 0.99 of it at
    // 1.6 -- so a low pitch closing fast is heard at 16 times itself.
    shift = std::min(shift, 16.0f);
    // Faster than sound is 16 too (dopplerOf's infinity held). A pitch that
    // is not a number, or is infinite, is the source's own rate whatever its
    // shift: heard so on macOS, and refused by iOS's mixer, which keeps the
    // rate its bus had (one for a new one).
    const float r = !std::isfinite(s.pitch) ? 1.0f : s.pitch * shift;
    h.rate = std::isfinite(r) ? std::max(lo, std::min(hi, r)) : 1.0f;
    // iOS's mixer holds the gain -- after the distance and the cone, which are
    // in it, for a mono source -- between AL_MIN_GAIN and AL_MAX_GAIN (held to
    // one), the maximum last: a minimum of 0.8 and a maximum of 0.2 is 0.2.
    // macOS's framework applies neither.
    auto bounds = [&](float v) {
        if (!ios) return v;
        return std::min(std::max(v, std::max(0.0f, s.min_gain)), std::min(1.0f, s.max_gain));
    };
    if (stereo) {
        h.left = h.right = bounds(volume);
        return h;
    }
    const float distance = lengthOf(d);
    // A distance or cone gain that is no number is silence (see distanceGain
    // and coneGain), before the bounds, as a gain of 0 is.
    float v = volume * (ios ? distanceGainIOS(s, c, distance) : distanceGain(s, c, distance)) * coneGain(s, to);
    if (!std::isfinite(v)) v = 0.0f;
    volume = bounds(v);
    // Its azimuth in the listener's frame: ahead is at, right is at x up.
    float at[3] = {l.orientation[0], l.orientation[1], l.orientation[2]};
    const float* up = l.orientation + 3;
    float right[3] = {at[1] * up[2] - at[2] * up[1], at[2] * up[0] - at[0] * up[2], at[0] * up[1] - at[1] * up[0]};
    const float al = lengthOf(at), rl = lengthOf(right);
    const float ul = lengthOf(up);
    float x = 0.0f, z = 0.0f, y = 0.0f;
    if (al > 0.0f && rl > 0.0f) {
        x = dotOf(d, right) / rl;
        z = dotOf(d, at) / al;
        if (ul > 0.0f) y = dotOf(d, up) / ul;
    }
    float az = (x == 0.0f && z == 0.0f) || !std::isfinite(x) || !std::isfinite(z)
                   ? 0.0f
                   : std::atan2(x, z) * 180.0f / (float)M_PI;
    if (az > 90.0f) az = 180.0f - az;
    if (az < -90.0f) az = -180.0f - az;
    h.place = std::max(-1.0f, std::min(1.0f, az / (ios ? kPanSpanIOS : kPanSpanMac)));
    float near = 0.0f;
    if (ios) {
        // Straight up, the spatial mixer puts a source hard left whatever its
        // azimuth -- at an elevation of exactly 90 and nowhere else (rendered
        // offline) -- and the framework hands it exactly 90 wherever the
        // source's length in floats rounds to its height: a horizontal part up
        // to some 3.5e-4 of the height (logged in the simulator, from 1e-9 to
        // 1e-2 of it at heights of 0.25 to 10). Straight down it hands the
        // mixer -89.9999847, never -90, so the azimuth pans it as anywhere
        // else: the middle exactly below, a side for a part to that side.
        if (y > 0.0f && std::isfinite(y) && std::sqrt(x * x + y * y + z * z) == y) h.place = -1.0f;
        // Closer than the reference distance the spatial mixer draws the pan
        // to the middle: 1 - d/ref of the centred sides mixed in, whatever
        // the curve -- not under AL_NONE, where the framework hands it the
        // reference distance (logged and rendered offline: ref 1, azimuth 90,
        // at 0.5 -9.03/-1.38 dB, at 0.1 -3.93/-2.66).
        if (c.distance_model != 0 && s.reference_distance > 0.0f && std::isfinite(distance))
            near = std::max(0.0f, std::min(1.0f, 1.0f - std::min(distance, 10000.0f) / s.reference_distance));
    }
    const float phi = (h.place + 1.0f) * (float)M_PI / 4.0f;
    const float centre = (float)M_SQRT1_2;
    h.left = volume * ((1.0f - near) * std::cos(phi) + near * centre);
    h.right = volume * ((1.0f - near) * std::sin(phi) + near * centre);
    if (!std::isfinite(h.left) || !std::isfinite(h.right)) h.left = h.right = 0.0f;
    return h;
}

// What a source is heard as (heardOf), told to its voice if it has one: two
// words stored for the voice, which the mixer reads at its next render and
// ramps to over 3 ms. A position, gain or pitch set every frame for every
// source is arithmetic and two stores.
void applyHeard(Source& s) {
    const Heard h = heardOf(s);
    s.place = h.place;
    s.rate = h.rate;
    if (s.voice >= 0) ios32_almix_params(mix(), static_cast<uint32_t>(s.voice), h.left, h.right, h.rate, h.own);
}

// Every source's of the current context, when its listener moves or turns or
// its distance model, Doppler factor or speed of sound changes.
void applyHeards() {
    for (auto& [name, s] : W().sources)
        if (s.context == W().current) applyHeard(s);
}

// The source's state brought up to date with what the mixer has done, before
// any question that depends on it is answered: a source whose voice has
// played its queue out, and does not loop, is stopped, its voice let go. A
// looping one never plays out: a guest may poll AL_SOURCE_STATE on its looping
// music once a frame, for ever, and AL_PLAYING is the right answer.
//
// And an engine found stopped under the sources is noticed here as often as
// not -- the guest asks once a frame, the system's notice comes when it comes
// -- and started again if it may be (see the system's side). The voices stand
// where the mixer last had them meanwhile: nothing is found played out that
// the mixer has not played out.
bool noticeStop();
void retry();
void settle(unsigned name, Source& s) {
    if (s.state != kPlaying && s.state != kPaused) return;
    if (noticeStop() || W().stalled) retry();
    if (s.state != kPlaying || s.held) return;
    Ios32AlmixVoice v;
    if (!said(s, &v) || v.mode != IOS32_ALMIX_ENDED) return;
    s.state = kStopped;
    letGo(s);
    if (traceOn()) NSLog(@"ios32: altrace engine source %u played out", name);
}

// The source's buffer queue, counted as OpenAL counts it, and how many of
// them are processed: every one, once the source is stopped -- that is what a
// stop means to a queue, and the framework answers it of a buffer queued after
// the stop too -- and none while it is initial. While it plays, the buffers
// the mixer has passed the end of, counted as it passes it; while it stands,
// those it had passed then. For a static source none, because its one buffer
// finishing is the source stopping. A looping queue counts from its head again
// each time it goes round: the framework's PROCESSED goes back to 0 at each
// lap's head (measured on macOS 26.7 and in the iOS simulator). Until the
// mixer has taken a play up, those before where it started: none but on iOS,
// whose play from an offset counts them at once.
size_t buffersBefore(const Source& s, int64_t at);
size_t processedCount(const Source& s) {
    if (s.state == kStopped) return s.queue.size();
    if (s.state == kInitial || s.type != kStreaming) return 0;
    if (standing(s)) return std::min(s.played, s.queue.size());
    Ios32AlmixVoice v;
    if (!said(s, &v)) return s.from > 0 ? std::min(buffersBefore(s, s.from), s.queue.size()) : 0;
    if (v.entry < s.head) return 0;
    return (size_t)std::min<uint64_t>(v.entry - s.head, s.queue.size());
}

// Whether a source may take one of its context's voices to play: the
// framework's limit on how many it plays at once, the one place it is kept.
// Measured on macOS 26.7: 64, mono and stereo alike; on iOS, in the 27.2
// simulator: its mixer's 32 buses, of which 31 take a mono source and every
// one a stereo source. A source holds its voice while it plays or is paused --
// its context current or not -- and lets it go at a stop, a rewind, a delete
// or its end; a play past the limit answers -1 and leaves the source as it
// was, never started later, and takes no other's voice. iOS's framework never
// turns a bus that took a stereo source back to mono, so once 32 stereo
// sources have played no mono one plays again; the engine does not copy that.
bool mayPlay(Source& s) {
    size_t all = 0, mono = 0;
    for (auto& [name, o] : W().sources) {
        if (&o == &s || o.context != s.context || o.voice < 0) continue;
        settle(name, o);
        if (o.voice < 0) continue;
        ++all;
        const Buffer* b = firstFilledOf(o);
        if (!b || b->channels != 2) ++mono;
    }
    const Buffer* b = firstFilledOf(s);
    const bool stereo = b && b->channels == 2;
    return all < law().voices && (stereo || mono < law().mono_voices);
}

// The source played from the start of its queue -- or, on iOS, from an offset
// set before the play, `from` frames into it -- on a voice of its own: the
// whole queue handed to the mixer, from the entry and frame it starts at,
// looping or not -- a static source's one buffer and a stream's queue alike:
// the framework loops a queue as it loops a sound, the whole queue going round,
// processed buffers included. Heard from the mixer's next render. A voice it
// had -- a play while it plays -- falls silent over the fade beside the new
// one. False, the source as it was, if no voice is free.
bool startPlaying(Source& s, int64_t from = 0) {
    // A voice first: with none free the play fails and the source is as it
    // was -- one playing goes on playing on its own voice -- as a play past
    // the framework's limit leaves it (see mayPlay).
    const int v = ios32_almix_claim(mix());
    if (v < 0) return false;
    quiet(s);
    s.pending = 0;
    s.frozen = 0;
    s.shown = 0;
    s.stopped_paused = false;
    s.from = from;
    s.voice = v;
    s.play = ++W().plays_begun;
    applyHeard(s);
    const std::vector<const Ios32AlmixSound*> e = entriesOf(s);
    const auto [entry, frame] = from > 0 ? entryOf(s, from) : std::pair<uint64_t, int64_t>{s.head, 0};
    ios32_almix_start(mix(), static_cast<uint32_t>(v), s.play, e.data(), e.size(), s.head, entry, (uint64_t)frame,
                      s.looping != 0);
    s.state = kPlaying;
    handed();
    return true;
}

// A context's sources gone, with it -- or every context's, with the device.
void dropSources(const Context* of = nullptr) {
    World& w = W();
    for (auto it = w.sources.begin(); it != w.sources.end();) {
        if (of && it->second.context != of) {
            ++it;
            continue;
        }
        forgetNotifications(it->first);
        letGo(it->second);
        it = w.sources.erase(it);
    }
}

// The observer of the engine's changes of configuration, let go with it.
void forgetConfiguration() {
    World& w = W();
    if (!w.configuration_observer) return;
    [[NSNotificationCenter defaultCenter] removeObserver:w.configuration_observer];
    [w.configuration_observer release];
    w.configuration_observer = nil;
}

// The engine and its source node, stopped and let go. Caught, for an engine
// the media services reset has taken.
void dropEngine() {
    World& w = W();
    if (!w.engine) return;
    @try {
        if (!w.dead) [w.engine stop];
    } @catch (NSException* e) {
        NSLog(@"ios32: the audio engine would not stop (%@); see al_engine.mm", e.reason);
    }
    [w.node release];
    w.node = nil;
    [w.engine release];
    w.engine = nil;
    w.output_rate = 0;
}

// Everything the device holds, given back.
void dropDevice() {
    World& w = W();
    dropSources();
    // Not the buffers: the framework's are the process's -- made, filled and
    // read with no device open, and still there once it is closed (measured)
    // -- so they go with the guest (Reset), not with its device.
    for (Context* c : w.contexts) delete c;
    w.contexts.clear();
    w.current = nullptr;
    forgetConfiguration();
    w.wanted = w.stalled = w.reconfigured = false;
    w.held_until = 0;
    ++w.retry_generation;
    w.retry_after = w.start_hold;
    dropEngine();
    // Nothing renders now: every voice let go is taken up, and what it held
    // freed.
    if (mixerMade()) {
        ios32_almix_tap(mix(), false);
        ios32_almix_pump(mix());
    }
}

bool isNan3(float x, float y, float z) {
    return std::isnan(x) || std::isnan(y) || std::isnan(z);
}

int bitsOf(float f) {
    int i;
    memcpy(&i, &f, sizeof i);
    return i;
}

// The source's three-number properties, or null.
float* triple(Source& s, int param) {
    switch (param) {
        case kPosition: return s.position;
        case kVelocity: return s.velocity;
        case kDirection: return s.direction;
        default: return nullptr;
    }
}

// The one-number float properties, which alSourcef sets and alGetSourcef
// reads. The integer forms take the distances and the cone as well, and not
// the pitch or the gains -- the framework answers AL_INVALID_ENUM for those.
float* scalar(Source& s, int param) {
    switch (param) {
        case kPitch: return &s.pitch;
        case kGain: return &s.gain;
        case kMinGain: return &s.min_gain;
        case kMaxGain: return &s.max_gain;
        case kMaxDistance: return &s.max_distance;
        case kRolloffFactor: return &s.rolloff;
        case kReferenceDistance: return &s.reference_distance;
        case kConeOuterGain: return &s.cone_outer_gain;
        case kConeInnerAngle: return &s.cone_inner;
        case kConeOuterAngle: return &s.cone_outer;
        default: return nullptr;
    }
}
bool isScalar(int param) {
    switch (param) {
        case kPitch: case kGain: case kMinGain: case kMaxGain: case kMaxDistance:
        case kRolloffFactor: case kReferenceDistance: case kConeOuterGain:
        case kConeInnerAngle: case kConeOuterAngle: return true;
        default: return false;
    }
}
bool takesInt(int param) {
    return param == kMaxDistance || param == kRolloffFactor || param == kReferenceDistance ||
           param == kConeOuterGain || param == kConeInnerAngle || param == kConeOuterAngle;
}
bool isOffset(int param) {
    return param == kSecOffset || param == kSampleOffset || param == kByteOffset;
}

// AL_LOOPING changed. A source that is playing or paused has its voice told
// now, without a break: one that starts looping goes round at the end of its
// queue -- a static source's one buffer on its sample, a stream's whole queue
// -- and one that stops finishes the lap it is in and stops after it, every
// buffer processed (measured on macOS 26.7 and in the iOS simulator alike, for
// a sound and for a queue). They used to be left as they were -- a sound set
// looping mid-play played once and fell silent while the source said
// AL_PLAYING, and one unset went on looping as AL_STOPPED -- and a queue did
// not loop at all.
void setLooping(unsigned name, Source& s, int value) {
    settle(name, s);
    const bool was = s.looping != 0;
    s.looping = value;
    const bool now = value != 0;
    if (was == now || s.voice < 0) return;
    ios32_almix_looping(mix(), static_cast<uint32_t>(s.voice), now);
    handed();
}

// Where `target`, in the queue's frames from its head, is: the entry of the
// queue (numbered as the queue is) and the frame in it. A target at the very
// end is the last buffer's end, which the mixer passes at once: the source
// stops there.
std::pair<uint64_t, int64_t> entryOf(const Source& s, int64_t target) {
    size_t k = 0;
    int64_t f = target;
    while (k + 1 < s.queue.size() && f >= framesOf(s.queue[k])) {
        f -= framesOf(s.queue[k]);
        ++k;
    }
    return {s.head + k, f};
}

// A playing source moved to `target`, in the queue's frames from its head: its
// voice told to go to the buffer the target is in and its frame there, from
// the mixer's next render. Until then the old offset is read and the buffers
// the seek passed are not processed yet -- which is how the framework answers
// before its mixer has taken a seek up -- and from then on the source is where
// the target and what the mixer has rendered since put it. Not a stop and a
// play, and not a gap: a guest that seeks every frame -- one holding its music
// to its clock does, whenever the answer disagrees -- hears the sound go on
// from each target.
void seek(Source& s, int64_t target) {
    const auto [entry, frame] = entryOf(s, target);
    if (s.voice < 0) return;
    ios32_almix_seek(mix(), static_cast<uint32_t>(s.voice), entry, (uint64_t)frame);
    handed();
}

// The whole buffers before a place in the queue: what a stream counts
// processed once it stands there, as seek() counts it -- the last buffer is
// processed only once the source has played it out.
size_t buffersBefore(const Source& s, int64_t at) {
    size_t k = 0;
    while (k + 1 < s.queue.size() && at >= framesOf(s.queue[k])) {
        at -= framesOf(s.queue[k]);
        ++k;
    }
    return k;
}

// An offset set, in the unit asked for. See "the offsets" above for the rules;
// a source with nothing queued takes any offset without a word, and keeps
// none.
void setOffset(unsigned name, Source& s, int param, double v) {
    settle(name, s);
    // Negative is refused before anything else, a source holding nothing
    // included (measured: -1 by alSourcei, alSourceiv or alSourcef is
    // AL_INVALID_VALUE there too, 0 is taken).
    if (v < 0.0) {
        fail(kInvalidValue);
        return;
    }
    if (s.queue.empty()) return;
    const int64_t target = toFrames(s, param, v);
    // iOS's framework, wherever the source is not playing: kept for the next
    // play while it is initial, and kept nowhere while it is paused or
    // stopped, where only a second or more in AL_SEC_OFFSET is refused --
    // whatever the queue holds -- and that not once it was stopped while
    // paused (measured: 0.9999 taken and 1.0 refused, of 0.5, 1.5, 2 and 3 s
    // sounds at 11025, 22050 and 44100 Hz stopped anywhere or played out; any
    // number of samples or bytes taken).
    if (law().offset_waits_for_play && s.state != kPlaying) {
        if (s.state == kInitial) {
            s.pending = target;
            s.shown = 0;
        } else if (s.state == kStopped && !s.stopped_paused && param == kSecOffset && v >= 1.0) {
            fail(kInvalidValue);
        }
        return;
    }
    // macOS's, on a stopped source (see "the offsets"): a second or more in
    // AL_SEC_OFFSET refused and the source left stopped, a smaller one or any
    // byte offset making it initial at 0, and a sample offset -- or any, once
    // it was stopped while paused -- making it initial, kept within the queue
    // and refused past it.
    if (s.state == kStopped) {
        const bool was_paused = s.stopped_paused;
        if (!was_paused && param == kSecOffset && v >= 1.0) {
            fail(kInvalidValue);
            return;
        }
        s.state = kInitial;
        s.stopped_paused = false;
        s.pending = 0;
        if (!was_paused && param != kSampleOffset) return;
        if (target > queueFrames(s)) {
            fail(kInvalidValue);
            return;
        }
        s.pending = target;
        return;
    }
    // Compared in whole frames: a byte past the last frame's first is taken.
    const int64_t left = queueFrames(s, processedCount(s));
    if (target > left) {
        fail(kInvalidValue);
        return;
    }
    // Playing in a context that is not current, it stands at the target and
    // goes on from there when its context is current again.
    if (s.state == kPlaying && s.held) {
        s.frozen = target;
        if (s.type == kStreaming) s.played = std::min(buffersBefore(s, target), s.queue.size());
        const auto [entry, frame] = entryOf(s, target);
        if (s.voice >= 0) {
            ios32_almix_pause(mix(), static_cast<uint32_t>(s.voice), entry, (uint64_t)frame);
            handed();
        }
        return;
    }
    if (s.state == kPlaying) return seek(s, target);
    if (s.state != kInitial) {
        quiet(s);
        s.state = kInitial;
    }
    s.pending = target;
}

// ---- the system's side
//
// An engine the system stops -- an interruption, a change of route or format
// -- stops rendering. The mixer is not the engine's: its voices simply stand
// where it last had them, as the framework's sources stand while the system
// has stopped their graph, AL_PLAYING, their offsets and AL_BUFFERS_PROCESSED
// as they were, and go on from there once the engine renders again. A play, a
// pause, a stop, a rewind, a seek, a queue or an unqueue in the meantime is
// told to the mixer and taken up at once, nothing rendering (handed()), so a
// source played meanwhile is AL_PLAYING at its beginning and heard from there.
// What is heard again: the playing sources of the current context, when the
// system lets go -- at an interruption's end that says to resume, at once
// after a change of configuration or on a new engine, back from the background
// -- or when the guest takes the session back. (When every source had a
// player node of its own, an engine stopped flushed every node and called
// every completion handler of what it flushed, so each source had to be taken
// off its node where it stood and handed back from there; none of that is
// left.)
//
// Who may start the engine. Nothing while an interruption lasts, while the app
// is in the background, or while the session awaits the guest (`awaiting`).
// Otherwise the system's answers and the guest's taking of its session back
// start it whenever they can ("forced"); anything else -- a play,
// alcMakeContextCurrent, alcProcessContext, a question that finds the engine
// stopped -- not within half a second (`start_hold`) of a refused start or of
// a stop found before the system's notice of it was answered: a guest's poll
// is not to start the engine over Siri or a call in the moment before the
// interruption's beginning is answered, nor before a change of configuration
// is, nor ask sixty times a second for what was refused. A forced start that
// is refused the engine tries again by itself, on its queue, half a second
// later and then one, two and four, until one is taken or the system says
// otherwise (scheduleRetry): a guest whose looping music is never asked about
// is not to stay silent until its next sound effect.

// The engine is to be started again, its sources waiting where they stand.
// Said wherever that is found, whatever found it: a play made while an
// interruption lasted, with nothing else stalled -- the device closed in the
// guest's own listener and opened again, say -- was once left unheard for
// good, revive() having nothing it thought to start.
void markStalled() {
    World& w = W();
    if (!w.stalled) ++w.stalls;
    w.stalled = true;
}

// Whether the session holds every start back: an interruption, the
// background, or the guest's say awaited.
bool held() {
    const World& w = W();
    return w.interrupted || w.background || w.awaiting;
}

// The engine has stopped under the sources, or is about to be stopped for the
// system: to be started again, and not wanted running until it is. `until` is
// when the system said so; nothing is carried past it, since nothing moves
// but what the mixer renders.
void stallAll(double = 0) {
    World& w = W();
    markStalled();
    w.wanted = false;
}

// A stop found before the system has said anything of it: no start nobody
// forced for `start_hold`, which is time for the notice -- an interruption's
// beginning, a change of configuration -- to be answered first; and whatever
// was told the mixer since its last render taken up, nothing rendering.
void stoppedUnder() {
    World& w = W();
    if (traceOn()) NSLog(@"ios32: altrace engine found stopped under its sources");
    stallAll();
    w.held_until = std::max(w.held_until, hostNow() + w.start_hold);
    ios32_almix_pump(mix());
}

// Whether the engine was found stopped under the sources -- started by this
// file, not stopped by it, and not running.
bool noticeStop() {
    World& w = W();
    if (!w.wanted || !w.engine || w.engine.isRunning) return false;
    stoppedUnder();
    return true;
}

// The engine running again, its sources heard from where they stand. Not
// while the session holds every start back (held()); not, unless `forced`,
// within `start_hold` of a refusal or of a stop found unannounced (see "who
// may start the engine" above); and never an engine made for it: with none,
// there is nothing to start. If the engine stops again just after the start
// -- a second change of configuration, as a Bluetooth connect often brings --
// the sources wait for the next answer. False if the engine is not running
// afterwards.
bool revive(bool forced) {
    World& w = W();
    if (!w.engine) return false;
    if (!w.engine.isRunning && w.wanted) stoppedUnder();
    if (held()) return false;
    if (!w.engine.isRunning) {
        if (!forced && hostNow() < w.held_until) return false;
        if (!startEngine()) return false;
        if (w.stalled) ++w.revivals;
        w.stalled = false;
        w.wanted = true;
        if (traceOn()) NSLog(@"ios32: altrace engine running again");
        // m32run --alinterrupt stops the engine here, as a second change of
        // configuration arriving just after the first's start would.
        if (w.on_handed_back) w.on_handed_back();
        if (!w.engine.isRunning) {
            stoppedUnder();
            return false;
        }
        return true;
    }
    w.wanted = true;
    w.stalled = false;
    return true;
}

// revive() again while the engine waits for nothing the system said: a stop
// nothing announced, or a start that was refused -- once `start_hold` has
// passed, at a guest's question.
void retry() {
    if (W().stalled && !held()) revive();
}

// Whether a source that cannot be heard now is to wait to be heard rather
// than be stopped: the system is why.
bool waiting() { return W().stalled || held(); }

// A source standing still -- paused, or held for its context -- to be heard
// again from where it stands: its voice told to come back in over the ramp.
// If the engine cannot run and the system is why, it waits, AL_PLAYING, to be
// heard once it does; otherwise it is stopped, as a source that cannot be
// heard is.
void hear(Source& s) {
    if (!ensureRunning()) {
        if (!waiting()) return stopAtOnce(s);
        markStalled();
    }
    if (s.voice < 0) return;
    ios32_almix_resume(mix(), static_cast<uint32_t>(s.voice));
    handed();
}

// The source node every voice is heard through, connected straight to the
// output in the hardware's format -- its rate, two channels, float, a buffer
// a channel -- so that nothing stands between the mixer and the output: no
// main mixer and no converter. Its render block is the mixer's render side and
// nothing else: it allocates, frees, locks, logs and waits for nothing, and
// sends no message. Made again when the hardware's rate is not the one it
// renders at -- after a change of route, or when a start after one was refused
// -- or when asked, always with the engine stopped: a source node's format is
// fixed when it is made.
void connectSourceNode(bool again) {
    World& w = W();
    if (!w.engine) return;
    double rate = w.manual_rate;
    if (!(rate > 0)) rate = [w.engine.outputNode outputFormatForBus:0].sampleRate;
    if (!(rate > 0)) rate = kRate;
    if (w.node && !again && rate == w.output_rate) return;
    if (w.node) {
        @try {
            if (!w.dead) [w.engine detachNode:w.node];
        } @catch (NSException* e) {
            NSLog(@"ios32: the audio engine's source node would not be let go (%@); see al_engine.mm", e.reason);
        }
        [w.node release];
        w.node = nil;
    }
    AVAudioFormat* f = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    Ios32AlmixRender* render = mixer().render;
    w.node = [[AVAudioSourceNode alloc]
        initWithFormat:f
           renderBlock:^OSStatus(BOOL* silence, const AudioTimeStamp*, AVAudioFrameCount frames, AudioBufferList* out) {
             if (!out) return noErr;
             if (out->mNumberBuffers < 2) {
                 // Not the format the node was made with: zeros, and said so.
                 for (UInt32 i = 0; i < out->mNumberBuffers; ++i)
                     if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
                 if (silence) *silence = YES;
                 return noErr;
             }
             float* left = static_cast<float*>(out->mBuffers[0].mData);
             float* right = static_cast<float*>(out->mBuffers[1].mData);
             // False only when nothing was mixed and both buffers are zeros:
             // the one case the hint not to process them may be given in.
             if (!ios32_almix_render(render, left, right, frames) && silence) *silence = YES;
             return noErr;
           }];
    @try {
        [w.engine attachNode:w.node];
        [w.engine connect:w.node to:w.engine.outputNode format:f];
    } @catch (NSException* e) {
        NSLog(@"ios32: the audio engine's source node would not connect at %g Hz (%@); see al_engine.mm", rate,
              e.reason);
    }
    [f release];
    w.output_rate = rate;
    ios32_almix_output_rate(mix(), rate);
}

// AVAudioEngineConfigurationChangeNotification: the engine has stopped and
// uninitialised itself, its nodes still attached and connected. The engine
// started again -- with the source node made again at the hardware's rate
// first if that has moved, or if asked; and a start it refuses, now or after
// an interruption or the background, is tried again so (`reconfigured`).
// One that comes while the engine runs asks nothing, unless the source node is
// to be connected again.
void reconfigure(bool reconnect, double when) {
    World& w = W();
    // The range a rate is held to is reckoned from the hardware's rate, which
    // a change the engine ran through may have changed too.
    const double was = w.hardware_rate;
    readHardwareRate();
    if (w.engine.isRunning && !reconnect) {
        if (w.hardware_rate != was)
            for (auto& [name, s] : w.sources) applyHeard(s);
        return;
    }
    stallAll(when);
    if (w.engine.isRunning) [w.engine stop];
    // Nothing renders now: what was told the mixer since its last render is
    // taken up, and every voice that was being heard comes back in over the
    // ramp when rendering does (revive's own pump is for a stop it finds; this
    // stop is this file's).
    ios32_almix_pump(mix());
    w.reconfigured = true;
    connectSourceNode(reconnect);
    // Every source's heard values worked out again before it is heard.
    for (auto& [name, s] : w.sources) applyHeard(s);
    revive(true);
}

// AVAudioSessionMediaServicesWereResetNotification: every object of the
// engine's is dead, and nothing is asked of it but to stop, inside a catch.
// Then a new engine and source node, and the sources heard on from where the
// mixer had them: the mixer is not the engine's, and its voices and the
// buffers' sound are memory, and stay.
void rebuild(double when) {
    World& w = W();
    w.dead = true;
    stallAll(when);
    forgetConfiguration();
    @try {
        [w.engine stop];
    } @catch (NSException* e) {
        NSLog(@"ios32: the old audio engine would not stop (%@); see al_engine.mm", e.reason);
    }
    dropEngine();
    w.dead = false;
    ios32_almix_pump(mix());
    if (!ensureEngine()) return;
    for (auto& [name, s] : w.sources) applyHeard(s);
    revive(true);
}

// For an interruption, whose stop the system has made (or is about to), and
// for the background, where it would: the engine paused, and every source
// standing where the mixer last had it -- exactly, the mixer's own place.
void stopForTheSystem(double when) {
    World& w = W();
    if (!w.engine) return;
    if (w.engine.isRunning) [w.engine pause];
    stallAll(when);
    ios32_almix_pump(mix());
}

void endInterruption();

// The engine's own retry of a forced start that was refused: on its queue,
// `retry_after` from now -- half a second, then one, two and four, and four
// from there -- while sources wait. An end's retry ends the interruption
// again (forced, as the end was); any other's is revive() with the hold let go
// but the session's say kept. A retry queued later, the beginning of an
// interruption, the background or the device's close makes it stale.
void scheduleRetry(bool end) {
    World& w = W();
    const uint64_t generation = ++w.retry_generation;
    const double after = w.retry_after;
    w.retry_after = std::min(4.0, after * 2);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(after * NSEC_PER_SEC)), systemQueue(), ^{
      Entry e;
      World& v = W();
      if (generation != v.retry_generation || !v.engine) return;
      if (v.engine.isRunning && !v.stalled) return;
      v.start_refused = false;
      if (end) {
          endInterruption();
      } else {
          v.held_until = 0;
          revive();
      }
      if (v.start_refused) scheduleRetry(end);
    });
}

// A newer word from the system: the engine's own retry is stale, and the next
// one waits its first half second again.
void forgetRetry() {
    World& w = W();
    ++w.retry_generation;
    w.retry_after = w.start_hold;
}

const char* nameOf(SystemEvent event) {
    switch (event) {
        case SystemEvent::kInterruptionBegan: return "an interruption began";
        case SystemEvent::kInterruptionEndedResume: return "an interruption ended, saying to resume";
        case SystemEvent::kInterruptionEnded: return "an interruption ended, not saying to resume";
        case SystemEvent::kConfigurationChanged: return "the configuration changed";
        case SystemEvent::kConfigurationChangedNewFormat: return "the configuration changed to a new format";
        case SystemEvent::kMediaServicesReset: return "the media services were reset";
        case SystemEvent::kEnteredBackground: return "the app went to the background";
        case SystemEvent::kEnteringForeground: return "the app is coming back from the background";
        case SystemEvent::kBecameActive: return "the app became active";
        case SystemEvent::kBecameActiveOverOtherAudio: return "the app became active over another app's audio";
    }
    return "?";
}

// An interruption ended, by the system's say or the app's return, or by the
// engine's own retry of one: the engine started at once. A start refused there
// leaves the session awaited -- not ours yet, a call still holds it -- so that
// no guest's question tries again in between, only the next end, the guest's
// taking of its session, the next return, or the retry the answer queues.
void endInterruption() {
    World& w = W();
    const bool was = w.interrupted || w.awaiting;
    w.interrupted = w.awaiting = false;
    w.start_refused = false;
    if (!revive(true) && was && w.start_refused) w.awaiting = true;
}

// What the engine's queue is marked with (see systemQueue).
char kOnTheSystemQueue = 0;

bool onTheSystemQueue() { return dispatch_get_specific(&kOnTheSystemQueue) != nullptr; }

// What each event means, on the engine's queue, under the lock as any OpenAL
// call is. `seen` is the number of the engine a change of configuration was
// posted for, and `when` the moment it was told.
//
// The policy, of an app in front with a session another can take:
//   - an interruption's end resumes only when it says to
//     (AVAudioSessionInterruptionOptionShouldResume); otherwise the sources
//     wait for the guest's taking of its session or the next return;
//   - coming back from the background ends any interruption and starts the
//     engine, as the app's own start did when it was launched;
//   - becoming active (after Control Center, Siri, a call answered from a
//     banner) ends an interruption only when no other app's audio would be
//     stopped by a start -- one playing that wants others silenced
//     (secondaryAudioShouldBeSilencedHint) while the guest's session would
//     not mix with it: the user may have started their music from Control
//     Center, which interrupted the guest. Over such audio nothing starts the
//     engine, not even a guest's question, until one of the others does;
//   - a beginning told before the guest took its session back, and answered
//     after it -- behind the lock -- is over, and is not answered.
// A forced start refused in any of these the engine tries again by itself
// (scheduleRetry); the beginning of an interruption or the background makes
// any such retry stale.
void answerSystem(SystemEvent event, uint64_t seen, double when) {
    Entry e;
    World& w = W();
    ++w.answers;
    if (!onTheSystemQueue()) ++w.answers_elsewhere;
    w.start_refused = false;
    bool end = false;
    switch (event) {
        case SystemEvent::kInterruptionBegan:
            if (when < w.activated) break;
            forgetRetry();
            w.interrupted = true;
            w.interrupted_session = w.engine ? w.session : 0;
            stopForTheSystem(when);
            break;
        case SystemEvent::kInterruptionEndedResume:
            end = true;
            endInterruption();
            break;
        case SystemEvent::kInterruptionEnded:
            if (w.interrupted) {
                w.interrupted = false;
                if (w.interrupted_session == w.session) w.awaiting = true;
            }
            break;
        case SystemEvent::kConfigurationChanged:
        case SystemEvent::kConfigurationChangedNewFormat:
            if (!w.engine || (seen && seen != w.engine_generation)) return;
            reconfigure(event == SystemEvent::kConfigurationChangedNewFormat, when);
            break;
        case SystemEvent::kMediaServicesReset:
            if (w.engine) rebuild(when);
            break;
        case SystemEvent::kEnteredBackground:
            forgetRetry();
            w.background = true;
            stopForTheSystem(when);
            break;
        case SystemEvent::kEnteringForeground:
        case SystemEvent::kBecameActive:
            w.background = false;
            end = true;
            endInterruption();
            break;
        case SystemEvent::kBecameActiveOverOtherAudio:
            // Nothing started over it: a session that is not running waits,
            // and the engine's own retry of an end -- queued when a start was
            // refused, during a call, say -- is stale: run, it would end the
            // interruption and start the engine over the user's music.
            w.background = false;
            forgetRetry();
            if (w.engine && (w.stalled || !w.engine.isRunning)) w.awaiting = true;
            break;
    }
    if (w.start_refused && w.engine && !w.background) scheduleRetry(end);
    if (w.engine)
        NSLog(@"ios32: audio engine: %s; engine running %d, sources %s", nameOf(event),
              (int)w.engine.isRunning, w.stalled ? "held where they stood" : "heard");
}

// The engine's own serial queue, which every notification's answer is put on:
// never answered on the thread that delivered it, which may be one of
// AVFAudio's own (a change of configuration) or AVAudioSession's. Marked, so
// that an answer can tell it is on it.
dispatch_queue_t systemQueue() {
    static const dispatch_queue_t q = [] {
        dispatch_queue_t made = dispatch_queue_create("ios32.alengine.system", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(made, &kOnTheSystemQueue, &kOnTheSystemQueue, nullptr);
        return made;
    }();
    return q;
}

// Whether a start now would stop another app's audio: some is playing that
// wants others silenced, and the guest's session would not mix with it. Read
// on the engine's queue, outside the lock: each is a call to the audio server,
// not to be made on the main thread that told of the app's activity. Never on
// macOS, which has no session.
bool otherAudioWouldStop() {
#if TARGET_OS_IPHONE
    AVAudioSession* session = [AVAudioSession sharedInstance];
    if (!session.secondaryAudioShouldBeSilencedHint) return false;
    const bool mixes = [session.category isEqualToString:AVAudioSessionCategoryAmbient] ||
                       (session.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers);
    return !mixes;
#else
    return false;
#endif
}

void queueSystem(SystemEvent event, uint64_t seen, double when) {
    dispatch_async(systemQueue(), ^{
      SystemEvent e = event;
      if (e == SystemEvent::kBecameActive && otherAudioWouldStop()) e = SystemEvent::kBecameActiveOverOtherAudio;
      answerSystem(e, seen, when);
    });
}

#if TARGET_OS_IPHONE
// Whether what is playing goes on as the app is left. It did on a device for an
// app that declared so, under the categories that are heard with the screen
// dark; a standalone app is one to the system, which has what the app declared.
// The launcher declares nothing.
bool heardInTheBackground() {
    if (!processIsTheGuest()) return false;
    NSArray* modes = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIBackgroundModes"];
    if (![modes isKindOfClass:[NSArray class]] || ![modes containsObject:@"audio"]) return false;
    NSString* category = [AVAudioSession sharedInstance].category;
    return [category isEqualToString:AVAudioSessionCategoryPlayback] ||
           [category isEqualToString:AVAudioSessionCategoryPlayAndRecord];
}
#endif

// The session's notifications and the app's, observed once for the process
// when the first engine is made. Each only queues its answer, with the moment
// it was told; what it reads of the session's notice it reads here, on the
// thread that told it, and not under the engine's lock.
//
// An interruption's end is not promised -- the session may simply be given
// back -- and says whether to resume. UIKit says the app is back twice,
// WillEnterForeground (from the background) and then DidBecomeActive (also
// after an interruption that left the app in front: Siri, Control Center, a
// call taken from a banner) -- and whether another app's audio would be stopped
// by a start is read when the latter is answered, on the engine's queue (see
// otherAudioWouldStop). An app suspended in the background is not told
// of an interruption on any system this runs on (the reason that said so is
// gone since iOS 16, the SDK says); this stops the engine itself on the way
// there. An engine first made with the app in the background is told so as
// soon as the main thread can say, UIKit's state being the main thread's.
void observeTheSystem() {
#if TARGET_OS_IPHONE
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
      [nc addObserverForName:AVAudioSessionInterruptionNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification* n) {
                    const double when = hostNow();
                    NSNumber* type = n.userInfo[AVAudioSessionInterruptionTypeKey];
                    NSNumber* options = n.userInfo[AVAudioSessionInterruptionOptionKey];
                    const bool resume = [options unsignedIntegerValue] & AVAudioSessionInterruptionOptionShouldResume;
                    queueSystem([type unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan
                                    ? SystemEvent::kInterruptionBegan
                                    : resume ? SystemEvent::kInterruptionEndedResume
                                             : SystemEvent::kInterruptionEnded,
                                0, when);
                  }];
      [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification*) {
                    queueSystem(SystemEvent::kMediaServicesReset, 0, hostNow());
                  }];
      [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification*) {
                    if (!heardInTheBackground()) queueSystem(SystemEvent::kEnteredBackground, 0, hostNow());
                  }];
      [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification*) {
                    queueSystem(SystemEvent::kEnteringForeground, 0, hostNow());
                  }];
      [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification*) {
                    queueSystem(SystemEvent::kBecameActive, 0, hostNow());
                  }];
      dispatch_async(dispatch_get_main_queue(), ^{
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground &&
            !heardInTheBackground())
            queueSystem(SystemEvent::kEnteredBackground, 0, hostNow());
      });
    });
#endif
}

}  // namespace

// ---- ALC

void* OpenDevice(const char*) {
    Entry e;
    World& w = W();
    // On iOS one device at a time: no device, and no error (see
    // Rules::one_device).
    if (w.device && law().one_device) return nullptr;
    // The value only has to be non-null and stable: al_bridge hands the
    // guest a token for it.
    if (!w.device) w.device = &w.buffers;
    return w.device;
}

// Everything on the device is let go with it, its contexts current or not and
// the sources in them -- not the buffers, which are the process's and outlive
// it (see dropDevice): the framework closes such a device and answers
// ALC_TRUE, and ALC_TRUE again for a device it has closed already -- measured
// on macOS 26.7; iOS's answers ALC_FALSE the second time, and leaves
// ALC_INVALID_ENUM (in the iOS 27.2 simulator). (It once was thought to refuse
// a device holding a buffer.)
bool CloseDevice(void* device) {
    Entry e;
    World& w = W();
    // The one device this file hands out is always this address, open or not.
    void* const ours = &w.buffers;
    if (!device || device != ours) {
        alcFail(kAlcInvalidDevice);
        return false;
    }
    if (!w.device && law().closed_device_refused) {
        alcFail(kAlcInvalidEnum);
        return false;
    }
    if (w.device) dropDevice();
    w.device = nullptr;
    return true;
}

// The attribute list is kept as the framework keeps it, for ALC_ALL_ATTRIBUTES
// to read back (see GetContextIntegers): none for no list; otherwise the pairs
// as given, up to the zero that ends them -- an enum it does not know of and
// ALC_REFRESH too -- and ALC_FREQUENCY with the mixer's rate after them if
// they have none, then the zero. Measured on macOS 26.7 ({ALC_FREQUENCY 22050}
// is 4103 22050 0, {} 4103 48000 0, {ALC_REFRESH 30} 4104 30 4103 48000 0)
// and on an iPhone 5 on iOS 9.0.2 ({ALC_FREQUENCY 22050} is 4103 22050 0:
// tools/devprobe's fw.openal.alcCreateContext:frequency22050). The rate is
// read when the list is, as the mixer's may not be known yet here. At most
// 64 pairs, which no list of OpenAL's has.
void* CreateContext(void* device, const int* attrs) {
    Entry e;
    World& w = W();
    if (!device || device != w.device) {
        alcFail(kAlcInvalidDevice);
        return nullptr;
    }
    Context* c = new Context;
    c->listed = attrs != nullptr;
    c->add_rate = c->listed;
    for (int i = 0; attrs && i < 64 && attrs[2 * i]; ++i) {
        c->attributes.push_back(attrs[2 * i]);
        c->attributes.push_back(attrs[2 * i + 1]);
        if (attrs[2 * i] == kAlcFrequency) c->add_rate = false;
    }
    w.contexts.insert(c);
    return c;
}

// A context and its sources, and no other context's -- but not the current
// one. Asked to destroy the context that is current, macOS's framework leaves
// it, current, sources and all, and raises nothing (measured on macOS 26.7:
// destroyed again once no context is current, it goes without a word); an
// iPhone 5 on iOS 9.0.2 and the iOS 27.2 simulator's framework left it current
// too (tools/devprobe's fw.openal.alcDestroyContext.current). That line read
// an AudioUnit error, -10865, for alcGetError: left by the second context the
// case had made current -- which iOS's framework answers ALC_FALSE and an
// AUGraph error, and the engine makes current (docs/audio.md) -- or by the
// destroy; only the first is kept, and the line cannot say which. The engine
// raises nothing, as macOS's. This made none current and dropped it, and a
// guest that destroys its context before making none current -- and goes on,
// or makes it current again -- had no context and no sources here where it
// has both on a device.
void DestroyContext(void* context) {
    Entry e;
    World& w = W();
    Context* c = static_cast<Context*>(context);
    if (!w.contexts.count(c)) {
        alcFail(kAlcInvalidContext);
        return;
    }
    if (w.current == c) return;
    w.contexts.erase(c);
    dropSources(c);
    delete c;
}

// The mixer's master gain is the listener's gain of the context made current.
//
// And only the current context is heard. Measured, the framework renders the
// current context and no other: a source played in one context stood still,
// its offset and all, for the 300 ms another was current or none was, and
// went on from there when its own was current again. So the voices of the
// sources playing in the context going out stand where they are, held, and
// come back in when it comes back.
bool MakeContextCurrent(void* context) {
    Entry e;
    World& w = W();
    Context* c = static_cast<Context*>(context);
    if (c && !w.contexts.count(c)) {
        alcFail(kAlcInvalidContext);
        return false;
    }
    if (c != w.current) {
        for (auto& [name, s] : w.sources) {
            if (s.context != w.current || s.state != kPlaying || s.held) continue;
            settle(name, s);
            if (s.state != kPlaying) continue;
            stand(s);
            s.held = true;
        }
    }
    const bool changed = c != w.current;
    w.current = c;
    if (c) tellVolume();
    // A guest makes its context current, as it calls alcProcessContext, when
    // it means to be heard again -- at an interruption's end above all, and
    // the context may be the one that was current all along -- so the engine
    // is started again here if the system stopped it and has let it go.
    if (c && (noticeStop() || w.stalled)) revive();
    // And the sources of the one coming in heard again from where they stood
    // -- or left to wait, AL_PLAYING, if the system holds the engine still.
    if (changed)
        for (auto& [name, s] : w.sources) {
            if (s.context != c || !s.held) continue;
            s.held = false;
            if (s.state == kPlaying) hear(s);
        }
    return true;
}

void* GetCurrentContext() {
    Entry e;
    return W().current;
}

void* GetContextsDevice(void* context) {
    Entry e;
    World& w = W();
    return w.contexts.count(static_cast<Context*>(context)) ? w.device : nullptr;
}

// What the specification has the two calls mean -- updates held back while
// suspended, and applied at once by process -- the framework does not do:
// measured through the bridge on macOS 26.7 (m32run --aldiff, suspend/), a
// source suspended in its context plays on with the clock, one played while
// suspended plays and ends on time, a seek or a change of looping made while
// suspended takes effect at once, a stream drains, and process changes
// nothing; for a context current or not, for one suspended twice, and with no
// error for any of them. So neither changes what is heard here. This used to
// pause the whole engine, and a guest that suspends around its updates each
// frame, as the specification suggests, heard nothing.
//
// A guest calls process, as it calls alcMakeContextCurrent, when it means to
// be heard again -- at an interruption's end above all -- so that is also
// where the engine is started again if the system stopped it and has let it
// go since.
void ProcessContext(void*) {
    Entry e;
    if (noticeStop() || W().stalled) revive();
}

void SuspendContext(void*) {}

// The device's error. There is one device, so asked of none it is the same
// slot: AlBridge::teardown reads ALC's error away with alcGetError(NULL) so
// that a stale one is not the next guest's first answer, and that has to
// reach it here as it does on the framework. Of a device that is not open --
// closed -- macOS's answers ALC_INVALID_DEVICE; iOS's the same slot (measured:
// 0 after the close, and the second close's ALC_INVALID_ENUM).
int GetContextError(void* device) {
    Entry e;
    World& w = W();
    if (device && device != w.device && !law().alc_error_of_any_device) return kAlcInvalidDevice;
    const int err = w.alc_error;
    w.alc_error = kNoError;
    return err;
}

// What the framework answers, measured: ALC_MAJOR_VERSION and
// ALC_MINOR_VERSION are 1, with a device or without; anything else on a
// device -- ALC_FREQUENCY, ALC_REFRESH, ALC_SYNC, ALC_MONO_SOURCES,
// ALC_STEREO_SOURCES, an unknown enum -- writes nothing and raises nothing.
// One word at most, however many are offered; none for a size of zero or no
// array, which with no device is ALC_INVALID_VALUE. With no device, a question
// about one is ALC_INVALID_DEVICE (iOS: ALC_CAPTURE_SAMPLES ALC_INVALID_VALUE)
// and any other ALC_INVALID_ENUM -- each left for alGetError, not alcGetError,
// which is where the framework leaves an error it has no device to keep in.
//
// ALC_ATTRIBUTES_SIZE and ALC_ALL_ATTRIBUTES of a device are the current
// context's list (see CreateContext): its length, and its words -- all of them or, offered fewer
// words than it has, none -- 0 and nothing for a context made with no list.
// With no context current nothing is written, and iOS's leaves
// ALC_INVALID_VALUE (Rules::attributes_without_context). Measured on macOS
// 26.7 and, but for the words offered, on an iPhone 5 on iOS 9.0.2; this
// answered 0 for every context, the framework's answer for one made with no
// list alone.
void GetContextIntegers(void* device, int param, int size, int* values) {
    Entry e;
    World& w = W();
    const bool ours = device && device == w.device;
    if (!values || size <= 0) {
        if (!ours) fail(kAlcInvalidValue);
        return;
    }
    if (param == kAlcMajorVersion || param == kAlcMinorVersion) {
        values[0] = 1;
        return;
    }
    if (!ours) {
        fail(param == kAlcCaptureSamples                                ? law().capture_samples_without_device
             : param == kAlcAttributesSize || param == kAlcAllAttributes ? kAlcInvalidDevice
                                                                         : kAlcInvalidEnum);
        return;
    }
    if (param != kAlcAttributesSize && param != kAlcAllAttributes) return;
    if (!w.current) {
        if (law().attributes_without_context) alcFail(law().attributes_without_context);
        return;
    }
    const Context& c = *w.current;
    std::vector<int> list = c.attributes;
    if (c.add_rate) list.insert(list.end(), {kAlcFrequency, (int)(w.hardware_rate > 0 ? w.hardware_rate : kRate)});
    if (c.listed) list.push_back(0);
    if (param == kAlcAttributesSize) values[0] = (int)list.size();
    else if ((size_t)size >= list.size()) std::copy(list.begin(), list.end(), values);
}

// ---- AL: buffers

void GenBuffers(int n, unsigned* names) {
    Entry e;
    World& w = W();
    if (n < 0) {
        fail(kInvalidValue);
        return;
    }
    for (int i = 0; i < n; ++i) {
        unsigned name = w.next_name++;
        w.buffers[name] = Buffer{};
        if (names) names[i] = name;
    }
    if (n > 0) g_buffer_made.store(true, std::memory_order_relaxed);
}

// All or nothing: a name that is no buffer (AL_INVALID_NAME) or a buffer a
// source still holds (AL_INVALID_OPERATION) and none of them is deleted. The
// null name is passed over.
void DeleteBuffers(int n, const unsigned* names) {
    Entry e;
    World& w = W();
    if (n < 0) {
        fail(kInvalidValue);
        return;
    }
    if (!names) return;
    for (int i = 0; i < n; ++i)
        if (names[i] && !w.buffers.count(names[i])) {
            fail(kInvalidName);
            return;
        }
    for (int i = 0; i < n; ++i)
        if (names[i] && inUse(names[i])) {
            fail(kInvalidOperation);
            return;
        }
    for (int i = 0; i < n; ++i) {
        auto it = w.buffers.find(names[i]);
        if (it == w.buffers.end()) continue;
        ios32_almix_sound_release(mix(), it->second.sound);
        w.buffers.erase(it);
    }
}

// The framework's answers, which are not all the specification's: a rate of
// zero or less is taken and read back, so is a size that ends part way into a
// frame, and the null buffer is filled as any other once the process has made
// a buffer, and refused (AL_INVALID_OPERATION) before (see g_null_buffer). A
// buffer a source holds is not filled again (AL_INVALID_OPERATION). Refused,
// the buffer keeps what it held.
//
// In the framework's order (measured on macOS 26.7, a program of its own and
// m32run --aldiff): the null buffer before the process has made one, a name
// that is no buffer, the format, the bytes, and only then whether a source
// holds it -- a buffer attached and handed format 0, or no bytes, is
// AL_INVALID_VALUE, not AL_INVALID_OPERATION. iOS's looks at the bytes first
// and at whether a source holds the buffer before the format: a buffer
// attached and handed format 0 is AL_INVALID_OPERATION there, and no bytes
// AL_INVALID_VALUE (an iPhone 5 on iOS 9.0.2; Rules::held_before_format).
void BufferData(unsigned buffer, int format, const void* data, int size,
                int frequency) {
    Entry e;
    World& w = W();
    if (!buffer && !g_buffer_made.load(std::memory_order_relaxed)) {
        // AL_INVALID_VALUE on iOS (logged in the simulator), as its getters.
        fail(law().null_buffer_before);
        return;
    }
    auto it = buffer ? w.buffers.find(buffer) : w.buffers.end();
    if (buffer && it == w.buffers.end()) {
        fail(kInvalidValue);
        return;
    }
    if (law().held_before_format && size > 0 && data && inUse(buffer)) {
        fail(kInvalidOperation);
        return;
    }
    const Format f = formatOf(format);
    if (!f.known) {
        // Formats this does not know are not silently taken for PCM. Read as
        // 16-bit PCM, IMA4 comes out four times as long and as noise, and a
        // guest waiting for the sound to end waits four times as long as it
        // should. Refused as the framework refuses them, and nothing said
        // here: the framework says nothing either, and the bridge says it for
        // both backends (noteFormat in al_bridge.mm) -- a line only this
        // backend printed was read by the A/B crawl as this backend failing
        // where the framework had not, when the framework had refused the
        // same call.
        fail(kInvalidValue);
        return;
    }
    if (size <= 0 || !data) {
        fail(kInvalidValue);
        return;
    }
    // In use refuses every name: the null buffer too, while a source has it
    // queued (measured: AL_INVALID_OPERATION, initial, playing or stopped).
    if (inUse(buffer)) {
        fail(kInvalidOperation);
        return;
    }
    Buffer& b = buffer ? it->second : g_null_buffer;
    // The sound it had, given back: no source holds the buffer, and the mixer
    // frees the sound once its render side cannot reach it.
    ios32_almix_sound_release(mix(), b.sound);
    b.sound = nullptr;
    b.frequency = frequency;
    b.size = size;
    b.bits = f.bits;
    b.channels = f.channels;
    b.filled = true;
    // The engine is started with the first sound loaded, as it always was,
    // and a refusal to start is said and not the guest's error: the sound is
    // kept, and played if the engine will start later. With no device open
    // -- buffers are the process's, filled with none -- it is only copied.
    // The null buffer's sound is never heard (see bufferOf): not kept.
    if (buffer) {
        if (w.device) ensureRunning();
        b.sound = makeSound(data, f, size, frequency);
    }
    ++w.buffers_filled;
}

bool IsBuffer(unsigned buffer) {
    Entry e;
    // The null buffer is one; a name that is not one is macOS's framework's
    // AL_INVALID_VALUE as well as false (see AlBridge's `quietly`), and
    // iOS's false alone (logged in the simulator).
    if (!buffer || W().buffers.count(buffer)) return true;
    if (law().is_raises) fail(kInvalidValue);
    return false;
}

// The null buffer, name 0, as the framework answers it on macOS (measured,
// m32run --aldiff and the stage's m16_null.txt): alIsBuffer says it is one;
// until the process has made a buffer, alGetBufferi and alGetBufferiv write
// 0 with AL_INVALID_OPERATION and alGetBufferf leaves its word with the same;
// from then on they answer what alBufferData last filled it with (0 for
// each if nothing has), with no error, alGetBufferf the rate alone, and 0
// with the error of an unknown enum for any other property; its setters
// refuse every property; the 3- and fv- getters, every one.
bool nullBuffer(int param, int* value, bool asFloat) {
    const bool known = param == kBufferFrequency || (!asFloat && (param == kBufferBits || param == kBufferChannels ||
                                                                   param == kBufferSize));
    // True with *value set to the property; false with the error raised (and
    // an integer getter's word set to 0, as the framework sets it).
    if (!g_buffer_made.load(std::memory_order_relaxed)) {
        if (!asFloat) *value = 0;
        // iOS's framework answers AL_INVALID_VALUE there (logged in the
        // simulator), macOS's AL_INVALID_OPERATION.
        fail(law().null_buffer_before);
        return false;
    }
    if (!known) {
        if (!asFloat) *value = 0;
        fail(kInvalidEnum);
        return false;
    }
    const Buffer& n = g_null_buffer;
    *value = param == kBufferFrequency ? n.frequency : param == kBufferBits ? n.bits : param == kBufferChannels ? n.channels : n.size;
    return true;
}

void GetBufferi(unsigned buffer, int param, int* value) {
    Entry e;
    if (!value) return;
    if (buffer == 0) {
        nullBuffer(param, value, false);
        return;
    }
    *value = 0;
    auto it = W().buffers.find(buffer);
    if (it == W().buffers.end()) {
        fail(kInvalidValue);
        return;
    }
    const Buffer& b = it->second;
    switch (param) {
        case kBufferFrequency: *value = b.frequency; break;
        case kBufferBits: *value = b.bits; break;
        case kBufferChannels: *value = b.channels; break;
        case kBufferSize: *value = b.size; break;
        default: fail(kInvalidEnum); break;
    }
}

// AL_FREQUENCY, and nothing else: the framework answers the other three
// AL_INVALID_ENUM by this call, and every one of them by the vector form,
// leaving the guest's word as it was.
void GetBufferf(unsigned buffer, int param, float* value) {
    Entry e;
    if (!value) return;
    if (buffer == 0) {
        int v = 0;
        if (nullBuffer(param, &v, true)) *value = (float)v;
        return;
    }
    auto it = W().buffers.find(buffer);
    if (it == W().buffers.end()) {
        fail(kInvalidValue);
        return;
    }
    if (param == kBufferFrequency) *value = (float)it->second.frequency;
    else fail(kInvalidEnum);
}

// Refused before the name is looked at, a name that is none included.
void GetBufferfv(unsigned, int, float* values) {
    Entry e;
    if (values) fail(kInvalidEnum);
}

void BufferSet(unsigned, int) {
    Entry e;
    fail(kInvalidEnum);
}

void GetBuffer3(unsigned, int) {
    Entry e;
    fail(kInvalidEnum);
}

// ---- AL: sources

void GenSources(int n, unsigned* names) {
    Entry e;
    if (!live()) return;
    World& w = W();
    if (n < 0) {
        fail(kInvalidValue);
        return;
    }
    if (!n) return;
    ensureRunning();
    if (!ensureEngine()) {
        fail(kInvalidOperation);
        return;
    }
    for (int i = 0; i < n; ++i) {
        Source s;
        s.context = w.current;
        unsigned name = w.next_name++;
        applyHeard(w.sources.emplace(name, std::move(s)).first->second);
        if (names) names[i] = name;
    }
}

// More names than the context has sources is AL_INVALID_VALUE and nothing is
// deleted; otherwise they go in order, and a name that is no source of the
// context stops the rest (the no-source error: AL_INVALID_NAME on macOS,
// AL_INVALID_VALUE on iOS) with those before it gone. Both as the framework
// answers.
void DeleteSources(int n, const unsigned* names) {
    Entry e;
    if (!live()) return;
    World& w = W();
    const size_t mine = std::count_if(w.sources.begin(), w.sources.end(),
                                      [&](const auto& p) { return p.second.context == w.current; });
    if (n < 0 || static_cast<size_t>(n) > mine) {
        fail(kInvalidValue);
        return;
    }
    for (int i = 0; i < n && names; ++i) {
        auto it = w.sources.find(names[i]);
        if (it == w.sources.end() || it->second.context != w.current) {
            fail(law().no_source);
            return;
        }
        forgetNotifications(it->first);
        letGo(it->second);
        w.sources.erase(it);
    }
}

// A source of the current context's. A name that is none -- with no context,
// every name -- raises the no-source error on macOS (the no-context one with
// no context), and nothing on iOS.
bool IsSource(unsigned source) {
    Entry e;
    if (!W().current) {
        if (law().is_raises) live(Asks::kSource);
        return false;
    }
    auto it = W().sources.find(source);
    if (it != W().sources.end() && it->second.context == W().current) return true;
    if (law().is_raises) fail(law().no_source);
    return false;
}

// From the start, unless it is paused: a paused source carries on from where
// it was. With nothing queued it stays as it is; past the framework's limit on
// the voices a context plays at once it stays as it is too, and -1 is left for
// alGetError (see mayPlay). While the system holds the engine, a play makes the
// source AL_PLAYING at its beginning, to be heard when the engine runs again,
// as the framework's would be.
void SourcePlay(unsigned source) {
    Entry e;
    if (!live(Asks::kSource)) return;
    World& w = W();
    Source* s = findSource(source);
    if (!s) return;
    settle(source, *s);
    if (s->state == kPaused) {
        s->state = kPlaying;
        hear(*s);
        return;
    }
    if (s->queue.empty()) return;
    // A queue of the null buffer alone is not played: -1, and the source as
    // it was (measured, with one and with two; with another buffer it plays).
    // On iOS buffers never filled count as the null buffer does, and are
    // queued (see Rules::unfilled_queues).
    const bool unfilled_count = law().unfilled_queues;
    if (std::all_of(s->queue.begin(), s->queue.end(), [&](unsigned b) {
            return b == 0 || (unfilled_count && !bufferOf(b)->filled);
        })) {
        fail(kNothingToPlay);
        return;
    }
    // On iOS a play starts from an offset set while the source was initial,
    // if it is short of the queue's end -- from the start if it is past it --
    // and one at the very end is no play: -1, the source initial and reading
    // the end, the offset gone (measured).
    int64_t from = 0;
    if (law().offset_waits_for_play && s->state == kInitial && s->pending > 0) {
        const int64_t total = queueFrames(*s);
        if (s->pending == total) {
            fail(kNothingToPlay);
            s->pending = 0;
            s->shown = total;
            return;
        }
        if (s->pending < total) from = s->pending;
    }
    if (!mayPlay(*s)) {
        fail(kNoVoice);
        return;
    }
    if (!ensureRunning()) {
        if (!waiting()) return stopAtOnce(*s);
        if (!startPlaying(*s, from)) return fail(kNoVoice);
        markStalled();
        return;
    }
    if (!startPlaying(*s, from)) return fail(kNoVoice);
    ++w.plays;
    if (traceOn())
        NSLog(@"ios32: altrace engine play source %u, %zu buffer%s %lld frames (looping %d) on voice %d, engine "
              @"running %d",
              source, s->queue.size(), s->queue.size() == 1 ? "" : "s", (long long)queueFrames(*s), s->looping,
              s->voice, (int)w.engine.isRunning);
}

// A source that has never been played is left as it is: the framework
// answers AL_INITIAL after a stop of one, and AL_BUFFERS_PROCESSED 0 -- and on
// iOS forgets an offset set for its next play. A source stopped while paused
// goes on reading where it was paused (see "the offsets"), on both.
void SourceStop(unsigned source) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    settle(source, *s);
    if (s->state != kPlaying && s->state != kPaused) {
        if (s->state == kInitial && law().offset_waits_for_play) s->pending = s->shown = 0;
        return;
    }
    const bool paused = s->state == kPaused;
    quiet(*s);
    s->state = kStopped;
    s->stopped_paused = paused;
}

// Only a source that is playing: it stands where the mixer has it, its voice
// falling silent over the ramp.
void SourcePause(unsigned source) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    settle(source, *s);
    if (s->state != kPlaying) return;
    stand(*s);
    s->state = kPaused;
}

// A source initial already is left as it is -- on iOS but for an offset set
// for its next play, which a rewind forgets.
void SourceRewind(unsigned source) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    settle(source, *s);
    if (s->state == kInitial) {
        if (law().offset_waits_for_play) s->pending = s->shown = 0;
        return;
    }
    quiet(*s);
    s->state = kInitial;
    s->pending = s->shown = 0;
    s->stopped_paused = false;
}

// The ranges are the framework's: a negative pitch, gain or distance is
// AL_INVALID_VALUE and a pitch of zero is taken -- on iOS a maximum distance
// and a cone outer gain of zero are refused too; a cone outer gain past one,
// or NaN, is dropped without a word; the cone's angles are taken as they come;
// NaN is taken for every other property, and infinity where it is in range
// (m32run --aldiff), heardOf making of them what the framework makes heard. A
// property alSourcef does not set is AL_INVALID_OPERATION there, not
// AL_INVALID_ENUM -- which is what the framework answers.
void Sourcef(unsigned source, int param, float value) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    if (isOffset(param)) return setOffset(source, *s, param, value);
    float* p = scalar(*s, param);
    if (!p) {
        fail(kInvalidOperation);
        return;
    }
    const bool bounded = param == kMinGain || param == kMaxGain || param == kConeOuterGain;
    const bool angle = param == kConeInnerAngle || param == kConeOuterAngle;
    const bool positive = law().zero_distance_refused && (param == kMaxDistance || param == kConeOuterGain);
    if (!angle && (value < 0.0f || (positive && value == 0.0f))) {
        fail(kInvalidValue);
        return;
    }
    if (param == kConeOuterGain && !(value <= 1.0f)) return;
    if (bounded && value > 1.0f) {
        fail(kInvalidValue);
        return;
    }
    // A gain, a maximum distance or a cone outer gain equal to the one there
    // is left as it is -- so a zero keeps its sign: -0 and then 0 reads -0 --
    // and a pitch is taken as given (measured on macOS 26.7).
    if (*p == value && (param == kGain || param == kMaxDistance || param == kConeOuterGain)) return;
    *p = value;
    applyHeard(*s);
}

void Source3f(unsigned source, int param, float x, float y, float z) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    float* v = triple(*s, param);
    if (!v) {
        fail(kInvalidEnum);
        return;
    }
    // A NaN position is refused on both; a NaN velocity or direction on iOS
    // alone (Rules::source_direction_nan_refused), and heard, where it is
    // taken, as no Doppler shift and no cone (dopplerOf, coneGain).
    if (isNan3(x, y, z) && (param == kPosition || law().source_direction_nan_refused)) {
        fail(kInvalidValue);
        return;
    }
    v[0] = x;
    v[1] = y;
    v[2] = z;
    applyHeard(*s);
}

void Sourcefv(unsigned source, int param, const float* values) {
    Entry e;
    if (!values) return;
    if (param == kPosition || param == kVelocity || param == kDirection)
        return Source3f(source, param, values[0], values[1], values[2]);
    if (isScalar(param) || isOffset(param)) return Sourcef(source, param, values[0]);
    if (!live(Asks::kSource) || !findSource(source)) return;
    fail(kInvalidEnum);
}

// AL_BUFFER is the one with rules. Not while the source plays or is paused,
// and not a static buffer on a source with a queue (AL_INVALID_OPERATION); a
// name that is no buffer is AL_INVALID_VALUE (iOS: AL_INVALID_OPERATION).
// Otherwise the source holds that one buffer, or nothing, in whatever state it
// was in: a stopped source stays stopped with its new buffer counted
// processed, as the framework answers -- and on iOS an offset set for the
// next play is kept (measured: with the same buffer again, and after
// AL_BUFFER 0).
void Sourcei(unsigned source, int param, int value) {
    Entry e;
    if (!live(Asks::kSource)) return;
    World& w = W();
    Source* s = findSource(source);
    if (!s) return;
    switch (param) {
        case kBuffer: {
            settle(source, *s);
            if (s->state == kPlaying || s->state == kPaused) {
                fail(kInvalidOperation);
                return;
            }
            const unsigned b = static_cast<unsigned>(value);
            if (b && !w.buffers.count(b)) {
                fail(law().not_a_buffer);
                return;
            }
            if (b && s->type == kStreaming) {
                fail(kInvalidOperation);
                return;
            }
            // A buffer never filled: -50 on macOS, nothing attached (measured
            // with a program of its own); attached on iOS, and its play -1.
            if (b && !w.buffers[b].filled && !law().unfilled_queues) {
                fail(kParamErr);
                return;
            }
            s->queue.clear();
            s->played = 0;
            s->head = 0;
            if (!law().offset_waits_for_play) s->pending = 0;
            s->shown = 0;
            s->stopped_paused = false;
            if (b) s->queue.push_back(b);
            s->type = b ? kStatic : kUndetermined;
            // Mono or stereo, and its rate: what is heard of it changes.
            applyHeard(*s);
            return;
        }
        case kLooping: setLooping(source, *s, value); return;
        case kSourceRelative:
            if (value != 0 && value != 1) {
                fail(kInvalidValue);
                return;
            }
            s->relative = value;
            applyHeard(*s);
            return;
        default:
            if (isOffset(param)) return setOffset(source, *s, param, (double)value);
            if (takesInt(param)) return Sourcef(source, param, (float)value);
            fail(kInvalidEnum);
            return;
    }
}

void Source3i(unsigned source, int param, int x, int y, int z) {
    Entry e;
    if (param == kPosition || param == kVelocity || param == kDirection)
        return Source3f(source, param, (float)x, (float)y, (float)z);
    if (!live(Asks::kSource) || !findSource(source)) return;
    fail(kInvalidEnum);
}

void Sourceiv(unsigned source, int param, const int* values) {
    Entry e;
    if (!values) return;
    if (param == kPosition || param == kVelocity || param == kDirection)
        return Source3i(source, param, values[0], values[1], values[2]);
    Sourcei(source, param, values[0]);
}

// A property that is not one float is AL_INVALID_ENUM, and the guest's word is
// left as it was.
void GetSourcef(unsigned source, int param, float* value) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s || !value) return;
    if (isOffset(param)) {
        settle(source, *s);
        *value = (float)inUnits(*s, param, position(*s));
        return;
    }
    if (float* p = scalar(*s, param)) *value = *p;
    else fail(kInvalidEnum);
}

void GetSource3f(unsigned source, int param, float* x, float* y, float* z) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    float* v = triple(*s, param);
    if (!v) {
        fail(kInvalidEnum);
        return;
    }
    if (x) *x = v[0];
    if (y) *y = v[1];
    if (z) *z = v[2];
}

// Three words for a three-number property and one for the rest: never more
// than the property has, because the guest's array is only as long as that.
void GetSourcefv(unsigned source, int param, float* values) {
    Entry e;
    if (!values) return;
    if (param == kPosition || param == kVelocity || param == kDirection)
        return GetSource3f(source, param, &values[0], &values[1], &values[2]);
    GetSourcef(source, param, values);
}

void GetSourcei(unsigned source, int param, int* value) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s || !value) return;
    settle(source, *s);
    switch (param) {
        case kSourceState: *value = s->state; return;
        // A static source's one buffer; a stream answers 0, as the
        // framework's does.
        case kBuffer:
            *value = s->type == kStatic && !s->queue.empty() ? (int)s->queue.front() : 0;
            return;
        case kLooping: *value = s->looping; return;
        case kSourceRelative: *value = s->relative; return;
        // A guest that streams polls AL_BUFFERS_PROCESSED every frame to
        // decide how much to refill; one that only ever attaches a buffer asks
        // it to learn whether the buffer may be taken back.
        case kBuffersQueued: *value = (int)s->queue.size(); return;
        case kBuffersProcessed: *value = (int)processedCount(*s); return;
        case kSourceType: *value = s->type; return;
        default: break;
    }
    if (isOffset(param)) {
        *value = (int)inUnits(*s, param, position(*s));
        return;
    }
    if (takesInt(param)) *value = (int)*scalar(*s, param);
    else fail(kInvalidEnum);
}

// The integer forms of a three-number property answer the float's bits, not
// its value: the framework does, and a guest that asks this way has been
// reading those bits all along.
void GetSource3i(unsigned source, int param, int* x, int* y, int* z) {
    Entry e;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    float* v = triple(*s, param);
    if (!v) {
        fail(kInvalidEnum);
        return;
    }
    if (x) *x = bitsOf(v[0]);
    if (y) *y = bitsOf(v[1]);
    if (z) *z = bitsOf(v[2]);
}

void GetSourceiv(unsigned source, int param, int* values) {
    Entry e;
    if (!values) return;
    if (param == kPosition || param == kVelocity || param == kDirection)
        return GetSource3i(source, param, &values[0], &values[1], &values[2]);
    GetSourcei(source, param, values);
}

// Buffers appended to a source's queue, which makes it a streaming one.
//
// Each one queued while the source plays, or is paused, is handed to its voice
// as it arrives -- the mixer is told the queue as it now stands, and a buffer
// that comes while it plays is heard in its turn, one that joins a looping
// queue in the lap in progress -- and one queued while it is initial or
// stopped waits for the next play, which hands the mixer the whole queue from
// the start. The framework's answers: a source with a static buffer takes no
// queue (AL_INVALID_OPERATION); a name that is no buffer queues nothing
// (AL_INVALID_VALUE); a buffer with nothing in it queues nothing either, and
// still makes the source a streaming one (see kParamErr) -- on iOS it is
// queued, and never heard (Rules::unfilled_queues). Buffers of
// different formats are taken together, as they are there: both frameworks
// play every later buffer at the first buffer's rate (measured on macOS 26.7
// and in the iOS simulator), and so does the mixer; a buffer of another
// channel count is heard in its own channels, where macOS's framework reads its
// bytes in the first's layout and iOS's counts it in its own frames.
void SourceQueueBuffers(unsigned source, int n, const unsigned* buffers) {
    Entry e;
    if (!live(Asks::kSource)) return;
    World& w = W();
    Source* s = findSource(source);
    if (!s) return;
    if (n < 0) {
        fail(kInvalidValue);
        return;
    }
    if (!n || !buffers) return;
    if (s->type == kStatic) {
        fail(kInvalidOperation);
        return;
    }
    for (int i = 0; i < n; ++i)
        if (buffers[i] && !w.buffers.count(buffers[i])) {
            fail(kInvalidValue);
            return;
        }
    s->type = kStreaming;
    // The null buffer queues once it has been filled, as any buffer does
    // (measured: queued, counted, read back as AL_BUFFER 0, played after or
    // before another, and taken back as 0); before, nothing is queued -- nor
    // is a buffer never filled, until the source has had a filled one queued:
    // macOS's queues such a buffer behind one, in the same call or after it,
    // and after it was taken back (measured with a program of its own). On
    // iOS a buffer never filled is queued as one filled is, the null buffer
    // too once the process has made a buffer, and before that the null buffer
    // is AL_INVALID_OPERATION.
    bool formatted = s->formatted;
    for (int i = 0; i < n; ++i) {
        if (bufferOf(buffers[i])->filled) {
            formatted = true;
            continue;
        }
        if (!law().unfilled_queues) {
            if (formatted) continue;
            fail(kParamErr);
            return;
        }
        if (!buffers[i] && !g_buffer_made.load(std::memory_order_relaxed)) {
            fail(kInvalidOperation);
            return;
        }
    }
    s->formatted = formatted;
    settle(source, *s);
    const Buffer* heard = firstFilledOf(*s);
    const bool unheard = !heard || !heard->filled;
    for (int i = 0; i < n; ++i) s->queue.push_back(buffers[i]);
    if (s->state == kPlaying || s->state == kPaused) sendQueue(*s);
    // A queue that held nothing filled -- nothing, or only buffers never
    // filled -- may have a sound to be heard at now: mono or stereo, and its
    // rate (see firstFilledOf).
    if (unheard) applyHeard(*s);
}

// Buffers taken back from the head of a source's queue, by the rules the
// framework keeps, measured against it on macOS:
//
//   stopped or initial  any of the queue, processed or not; more than it holds
//                       is AL_INVALID_VALUE
//   playing or paused   only those processed; more is AL_INVALID_OPERATION --
//                       and none while it loops, when the whole queue goes
//                       round, processed buffers included (measured on macOS
//                       26.7 and in the iOS simulator)
//
// The names asked for are zeroed first, which is what a guest finds in them
// when nothing is taken back. A static source's buffer is its queue of one:
// taken back, the source holds nothing (AL_BUFFER 0, AL_UNDETERMINED), and
// the buffer is free to delete.
//
// That last is the case guests actually reach. A sound object of the era
// tears itself down with alSourceUnqueueBuffers(source, 1) on the source it
// gave a static buffer to, then alSourcei(AL_BUFFER, 0), checking alGetError
// after each and asserting on anything at all -- and it does that at every
// change of screen. This used to count only streamed buffers and answer
// AL_INVALID_VALUE, so such a guest stopped at its first change of screen.
void SourceUnqueueBuffers(unsigned source, int n, unsigned* buffers) {
    Entry e;
    if (buffers)
        for (int i = 0; i < n; ++i) buffers[i] = 0;
    if (!live(Asks::kSource)) return;
    Source* s = findSource(source);
    if (!s) return;
    if (n < 0) {
        fail(kInvalidValue);
        return;
    }
    if (!n) return;
    // Where the mixer has got to, before the count is compared with what the
    // guest asked for: a guest may unqueue on its own schedule rather than
    // off the back of an AL_BUFFERS_PROCESSED query, and the state decides
    // which rule applies.
    settle(source, *s);
    const size_t want = static_cast<size_t>(n);
    if (s->state == kPlaying || s->state == kPaused) {
        if (want > processedCount(*s) || (s->looping && s->type == kStreaming)) {
            fail(kInvalidOperation);
            return;
        }
    } else if (want > s->queue.size()) {
        fail(kInvalidValue);
        return;
    }
    // The offsets count from the head, and the head has moved: a paused
    // source's by what was taken off -- measured, a source paused 0.15 s into
    // its second buffer reads 0.15 s once the first is taken back -- and a
    // playing one's as its voice is numbered, the whole buffers before its
    // entry fewer. An offset set while initial reads the whole queue left
    // after any unqueue at all, which is what the framework answers -- and on
    // iOS is kept all the same, in frames from the new head, for the next play
    // (measured: two of 0.5 s, 0.1 set, the first taken back: 0.5 read, and
    // the play starts 0.1 into the second).
    for (size_t i = 0; i < want; ++i) {
        if (buffers) buffers[i] = s->queue.front();
        const int64_t gone = framesOf(s->queue.front());
        if (standing(*s)) s->frozen = std::max<int64_t>(0, s->frozen - gone);
        s->from = std::max<int64_t>(0, s->from - gone);
        s->queue.pop_front();
        ++s->head;
        if (s->played) --s->played;
    }
    if (s->state == kInitial && s->pending > 0) {
        if (law().offset_waits_for_play) s->shown = queueFrames(*s);
        else s->pending = queueFrames(*s);
    }
    s->stopped_paused = false;
    if (s->queue.empty()) s->type = kUndetermined;
    if (s->state == kPlaying || s->state == kPaused) sendQueue(*s);
    // The head has moved: mono or stereo, and its rate.
    applyHeard(*s);
}

// ---- ALC_EXT_ASA and AL_EXT_SOURCE_NOTIFICATIONS

namespace {

// ALC_EXT_ASA's properties and what the framework answers of each, measured
// on macOS 26.7 (m32run --aldiff): which object has it, how many bytes it is
// read and set as, what it reads before it is set, the range a set must be in
// (inclusive; outside, AL_INVALID_VALUE), and the property that must be on
// before it can be set (AL_INVALID_OPERATION if it is not, after the range is
// checked). A size short of the property is AL_INVALID_OPERATION too -- but
// for the reverb's EQ and quality, whose size is not looked at: a word is read
// whatever size is given, none included. A preset
// is a file the framework opens: it is never read (AL_INVALID_NAME), and a set
// is answered as one with no data is (AL_INVALID_VALUE).
//
// The room type the framework takes as it comes and does not survive a
// negative one (al_bridge.mm's asaValueHangs refuses all but the named ones
// on both backends before either is asked; the range here says the same, for
// an engine asked some other way). A reverb level that is not a number, or
// infinite, the framework answers -66743 (its unit's refusal, passed
// through) -- and keeps all the same, and reads back. The ranges of the reverb's EQ gain and
// bandwidth are what was measured on each side -- 18 taken and 19.9 refused,
// 0.5 taken and 0.3 refused -- not searched further.
struct AsaProperty {
    unsigned id;
    bool source;
    char kind;  // 'f' a float, 'i' an integer, 'b' a byte, 'p' a preset
    uint32_t initial;
    bool ranged;
    float lo, hi;
    unsigned gate;
    bool sized = true;
};
constexpr unsigned kAsaReverbOn = 0x72766f6e, kAsaReverbRoomType = 0x72767274;
constexpr unsigned kAsaReverbEqFreq = 0x72766566;
constexpr unsigned kAsaRogerBeepEnable = 0x7262656e, kAsaRogerBeepGain = 0x7262676e;
constexpr unsigned kAsaDistortionEnable = 0x6473656e;
constexpr AsaProperty kAsaProperties[] = {
    {kAsaReverbOn, false, 'i', 0, false, 0, 0, 0},
    {0x7276676c, false, 'f', 0, false, 0, 0, 0},           // ALC_ASA_REVERB_GLOBAL_LEVEL
    {kAsaReverbRoomType, false, 'i', 0, true, 0, 12, 0},  // the named ones; see below
    {0x72767073, false, 'p', 0, false, 0, 0, 0},           // ALC_ASA_REVERB_PRESET
    {0x72766567, false, 'f', 0, true, -18, 18, 0, false},  // ALC_ASA_REVERB_EQ_GAIN
    {0x72766562, false, 'f', 0x40400000, true, 0.5f, 4, 0, false},   // ..._EQ_BANDWITH, 3
    {kAsaReverbEqFreq, false, 'f', 0x44480000, true, 10, 20000, 0, false},  // ..._EQ_FREQ, 800
    {0x72767174, false, 'i', 0x20, false, 0, 0, 0, false},  // ALC_ASA_REVERB_QUALITY
    {0x7276736c, true, 'f', 0, true, 0, 1, 0},             // ALC_ASA_REVERB_SEND_LEVEL
    {0x6f63636c, true, 'f', 0, true, -100, 0, 0},          // ALC_ASA_OCCLUSION
    {0x6f627374, true, 'f', 0, true, -100, 0, 0},          // ALC_ASA_OBSTRUCTION
    {kAsaRogerBeepEnable, true, 'b', 0, false, 0, 0, 0},
    {0x72626f6e, true, 'b', 1, false, 0, 0, 0},            // ALC_ASA_ROGER_BEEP_ON
    {kAsaRogerBeepGain, true, 'f', 0, true, -100, 20, kAsaRogerBeepEnable},
    {0x7262736e, true, 'i', 0, true, 0, 2, kAsaRogerBeepEnable},  // ..._SENSITIVITY
    {0x72627470, true, 'i', 0, true, 0, 3, kAsaRogerBeepEnable},  // ..._TYPE
    {0x72627073, true, 'p', 0, false, 0, 0, 0},            // ALC_ASA_ROGER_BEEP_PRESET
    {kAsaDistortionEnable, true, 'b', 0, false, 0, 0, 0},
    {0x64736f6e, true, 'b', 1, false, 0, 0, 0},            // ALC_ASA_DISTORTION_ON
    {0x64736d78, true, 'f', 0, true, 0, 100, kAsaDistortionEnable},  // ..._MIX
    {0x64737470, true, 'i', 0, false, 0, 0, kAsaDistortionEnable},   // ..._TYPE
    {0x64737073, true, 'p', 0, false, 0, 0, 0},            // ALC_ASA_DISTORTION_PRESET
};
// What a roger beep's gain reads once the beep is turned on from off: the
// framework's unit's own default, -23.23 dB, whatever it was set to before.
constexpr uint32_t kAsaRogerBeepGainOn = 0xc1b9d70a;
// What the framework answers for a reverb level that is not a finite number,
// which it keeps all the same: its unit's refusal, passed through.
constexpr int kAsaUnitRefused = -66743;

const AsaProperty* asaProperty(unsigned id) {
    for (const AsaProperty& p : kAsaProperties)
        if (p.id == id) return &p;
    return nullptr;
}

// What iOS's framework does not have (measured in the iOS 27.2 simulator: every
// get and set of them AL_INVALID_NAME, whatever the size, and their names
// unknown to alcGetEnumValue): the roger beep and the distortion -- their
// presets aside, which it answers as macOS's does -- and the reverb's quality.
bool asaMacOnly(unsigned id) {
    switch (id) {
        case kAsaRogerBeepEnable: case 0x72626f6e: case kAsaRogerBeepGain: case 0x7262736e: case 0x72627470:
        case kAsaDistortionEnable: case 0x64736f6e: case 0x64736d78: case 0x64737470:
        case 0x72767174:
            return true;
        default:
            return false;
    }
}

// What a property reads before it is set: its own initial value -- but the
// room type, which iOS's framework reads as -1 until it is set, in every
// context (and the reverb's switch with it, which reads the room type).
uint32_t asaRead(const std::map<unsigned, uint32_t>& kept, const AsaProperty& p) {
    auto it = kept.find(p.id);
    if (it != kept.end()) return it->second;
    return p.id == kAsaReverbRoomType ? law().room_type_initial : p.initial;
}

// The property, its object's store, or an error: no context, a property this
// object does not have (the listener's asked of a source and the other way
// round included), or a name that is no source of the current context's.
int asaFind(bool source, unsigned property, unsigned sid, const AsaProperty** p,
            std::map<unsigned, uint32_t>** kept) {
    World& w = W();
    if (!w.current) return kInvalidEnum;
    *p = asaProperty(property);
    if (!*p || (*p)->source != source || (!law().asa_beep_distortion_quality && asaMacOnly(property)))
        return kInvalidName;
    if (source) {
        auto it = w.sources.find(sid);
        if (it == w.sources.end() || it->second.context != w.current) return kInvalidName;
        *kept = &it->second.asa;
    } else {
        *kept = &w.current->asa;
    }
    return kNoError;
}

}  // namespace

int ASASet(bool source, unsigned property, unsigned sid, const void* data, unsigned size) {
    Entry e;
    const AsaProperty* p = nullptr;
    std::map<unsigned, uint32_t>* kept = nullptr;
    if (int err = asaFind(source, property, sid, &p, &kept)) return err;
    if (p->kind == 'p' || !data) return kInvalidValue;
    if (p->sized && size < (p->kind == 'b' ? 1u : 4u)) return kInvalidOperation;
    uint32_t v = 0;
    if (p->kind == 'b') v = *static_cast<const uint8_t*>(data);
    else memcpy(&v, data, 4);
    if (p->kind == 'f' && !p->ranged) {
        float f;
        memcpy(&f, &v, 4);
        if (!std::isfinite(f)) {
            (*kept)[p->id] = v;
            return kAsaUnitRefused;
        }
    }
    if (p->ranged) {
        float f;
        memcpy(&f, &v, 4);
        const bool out = p->kind == 'f' ? (f < p->lo || f > p->hi)
                                        : ((int32_t)v < (int32_t)p->lo || (int32_t)v > (int32_t)p->hi);
        if (out) return kInvalidValue;
    }
    if (p->gate && asaRead(*kept, *asaProperty(p->gate)) == 0) return kInvalidOperation;
    if (p->id == kAsaRogerBeepEnable && v && !asaRead(*kept, *p)) (*kept)[kAsaRogerBeepGain] = kAsaRogerBeepGainOn;
    // iOS's takes an EQ frequency up to 20000 and keeps no more than 10000
    // (measured: 10001, 12000, 15000 and 20000 all read back 10000).
    if (p->id == kAsaReverbEqFreq) {
        float f;
        memcpy(&f, &v, 4);
        if (f > law().eq_freq_kept_up_to) {
            f = law().eq_freq_kept_up_to;
            memcpy(&v, &f, 4);
        }
    }
    (*kept)[p->id] = v;
    return kNoError;
}

// A word, or a byte for the switches, with *size the room on the way in and
// what was written on the way out. ALC_ASA_REVERB_ON reads the room type: the
// framework answers it so, set or not.
int ASAGet(bool source, unsigned property, unsigned sid, void* data, unsigned* size) {
    Entry e;
    const AsaProperty* p = nullptr;
    std::map<unsigned, uint32_t>* kept = nullptr;
    if (int err = asaFind(source, property, sid, &p, &kept)) return err;
    if (p->kind == 'p') return kInvalidName;
    if (!data || !size) return kInvalidValue;
    const unsigned bytes = p->kind == 'b' ? 1u : 4u;
    if (*size < bytes) return kInvalidOperation;
    const uint32_t v = asaRead(*kept, p->id == kAsaReverbOn ? *asaProperty(kAsaReverbRoomType) : *p);
    if (bytes == 1) *static_cast<uint8_t*>(data) = (uint8_t)v;
    else memcpy(data, &v, 4);
    *size = bytes;
    return kNoError;
}

// The framework's answers, measured: any event is taken (the three the
// extension names and every other number); no procedure is
// AL_INVALID_VALUE; the same source, event, procedure and data twice is -50,
// CoreAudio's kAudio_ParamError; a name that is no source is answered 0 and
// nothing is kept, and no context is needed -- on iOS a name that is no source
// of the current context's, a deleted one included, and no context at all are
// AL_INVALID_VALUE; and nothing is raised for alGetError. A source's
// registrations go with it.
int SourceAddNotification(unsigned source, unsigned id, uint64_t who) {
    Entry e;
    World& w = W();
    if (!who) return kInvalidValue;
    auto it = w.sources.find(source);
    if (law().notification_needs_source) {
        if (!w.current || it == w.sources.end() || it->second.context != w.current) return kInvalidValue;
    } else if (it == w.sources.end()) {
        return kNoError;
    }
    return w.notifications.insert({source, id, who}).second ? kNoError : kParamErr;
}

void SourceRemoveNotification(unsigned source, unsigned id, uint64_t who) {
    Entry e;
    W().notifications.erase({source, id, who});
}

// ---- AL: the listener

// A negative gain is AL_INVALID_VALUE on macOS; iOS's takes it and reads it
// back (measured). What it makes heard is inferred, not measured: its mixer is
// handed the gain in decibels and refuses what is no number, so the gain
// before it is taken to be heard, as after a NaN.
void Listenerf(int param, float value) {
    Entry e;
    if (!live()) return;
    if (param != kGain) {
        fail(kInvalidEnum);
        return;
    }
    if (value < 0.0f && !law().negative_listener_gain) {
        fail(kInvalidValue);
        return;
    }
    cur().listener.gain = value;
    if (std::isfinite(value) && !(value < 0.0f)) cur().listener.heard = value;
    tellVolume();
}

// A NaN, as both frameworks answer it (measured on macOS 26.7 with a program
// of its own, and on an iPhone 5 on iOS 9.0.2: tools/devprobe's
// fw.openal.listenerNaN lines): in the velocity it is taken, by
// alListener3f and alListenerfv alike, and raises nothing; in the position it
// is not taken, and alListenerfv raises AL_INVALID_VALUE and alListener3f
// macOS's AL_INVALID_VALUE or iOS's nothing (Rules::listener_position_nan);
// in the orientation, at or up, the same as the position's by alListenerfv.
// An infinity is taken everywhere. Both were refused here: a guest that set a
// velocity of NaN -- a speed divided by a time of zero -- read an error from
// it on this backend alone. A velocity that is no number is heard as no
// Doppler shift (dopplerOf), so nothing the mixer is told is NaN.
static void setListenerVector(int param, float x, float y, float z, bool vector) {
    if (!live()) return;
    Listener& l = cur().listener;
    float* v = param == kPosition ? l.position : param == kVelocity ? l.velocity : nullptr;
    if (!v) {
        fail(kInvalidEnum);
        return;
    }
    if (param == kPosition && isNan3(x, y, z)) {
        const int refused = vector ? kInvalidValue : law().listener_position_nan;
        if (refused) fail(refused);
        return;
    }
    v[0] = x;
    v[1] = y;
    v[2] = z;
    applyHeards();
}

void Listener3f(int param, float x, float y, float z) {
    Entry e;
    setListenerVector(param, x, y, z, false);
}

void Listenerfv(int param, const float* values) {
    Entry e;
    if (!values) return;
    if (param == kGain) return Listenerf(param, values[0]);
    if (param == kPosition || param == kVelocity)
        return setListenerVector(param, values[0], values[1], values[2], true);
    if (!live()) return;
    if (param != kOrientation) {
        fail(kInvalidEnum);
        return;
    }
    for (int i = 0; i < 6; ++i)
        if (std::isnan(values[i])) {
            fail(kInvalidValue);
            return;
        }
    memcpy(cur().listener.orientation, values, sizeof cur().listener.orientation);
    applyHeards();
}

// OpenAL 1.1 has no listener property that is one integer: AL_INVALID_ENUM,
// with a context or none -- which on macOS is the no-context error's number,
// and on iOS what it answers with no context too.
void Listeneri(int, int) {
    Entry e;
    fail(kInvalidEnum);
}

void Listener3i(int param, int x, int y, int z) {
    Listener3f(param, (float)x, (float)y, (float)z);
}

void Listeneriv(int param, const int* values) {
    Entry e;
    if (!values) return;
    if (param == kOrientation) {
        float f[6];
        for (int i = 0; i < 6; ++i) f[i] = (float)values[i];
        return Listenerfv(param, f);
    }
    if (param == kPosition || param == kVelocity)
        return Listener3i(param, values[0], values[1], values[2]);
    Listeneri(param, values[0]);
}

void GetListenerf(int param, float* value) {
    Entry e;
    if (!live() || !value) return;
    if (param == kGain) *value = cur().listener.gain;
    else fail(kInvalidEnum);
}

void GetListener3f(int param, float* x, float* y, float* z) {
    Entry e;
    if (!live()) return;
    Listener& l = cur().listener;
    const float* v = param == kPosition ? l.position : param == kVelocity ? l.velocity : nullptr;
    if (!v) {
        fail(kInvalidEnum);
        return;
    }
    if (x) *x = v[0];
    if (y) *y = v[1];
    if (z) *z = v[2];
}

// One word for the gain, three for a position or a velocity, six for the
// orientation -- what the property has, and no more: the guest's array is
// only as long as that, and three words for the gain wrote two past it.
void GetListenerfv(int param, float* values) {
    Entry e;
    if (!values) return;
    if (param == kGain) return GetListenerf(param, values);
    if (param != kOrientation) return GetListener3f(param, &values[0], &values[1], &values[2]);
    if (!live()) return;
    memcpy(values, cur().listener.orientation, sizeof cur().listener.orientation);
}

// What the framework answers for any: a zero written, and AL_INVALID_VALUE --
// with no context current too, on both (measured).
void GetListeneri(int, int* value) {
    Entry e;
    if (!value) return;
    *value = 0;
    fail(kInvalidValue);
}

// The float's bits, as the source's integer getters answer them.
void GetListener3i(int param, int* x, int* y, int* z) {
    Entry e;
    float f[3];
    if (!live()) return;
    Listener& l = cur().listener;
    const float* v = param == kPosition ? l.position : param == kVelocity ? l.velocity : nullptr;
    if (!v) {
        fail(kInvalidEnum);
        return;
    }
    memcpy(f, v, sizeof f);
    if (x) *x = bitsOf(f[0]);
    if (y) *y = bitsOf(f[1]);
    if (z) *z = bitsOf(f[2]);
}

void GetListeneriv(int param, int* values) {
    Entry e;
    if (!values) return;
    if (param == kPosition || param == kVelocity)
        return GetListener3i(param, &values[0], &values[1], &values[2]);
    if (param != kOrientation) return GetListeneri(param, values);
    if (!live()) return;
    for (int i = 0; i < 6; ++i) values[i] = bitsOf(cur().listener.orientation[i]);
}

// ---- AL: the global state

void DistanceModel(int model) {
    Entry e;
    if (!live()) return;
    if (model != 0 && (model < 0xD001 || model > 0xD006)) {
        fail(kInvalidValue);
        return;
    }
    cur().distance_model = model;
    applyHeards();
}

// NaN is taken by these three, as the framework takes it (m32run --aldiff),
// and heard as no Doppler shift (dopplerOf).
void DopplerFactor(float value) {
    Entry e;
    if (!live()) return;
    if (value < 0.0f) {
        fail(kInvalidValue);
        return;
    }
    cur().doppler_factor = value;
    applyHeards();
}

void DopplerVelocity(float value) {
    Entry e;
    if (!live()) return;
    if (value <= 0.0f) {
        fail(kInvalidValue);
        return;
    }
    cur().doppler_velocity = value;
}

void SpeedOfSound(float value) {
    Entry e;
    if (!live()) return;
    if (value <= 0.0f) {
        fail(law().bad_speed_of_sound);
        return;
    }
    cur().speed_of_sound = value;
    applyHeards();
}

double GetGlobal(int param) {
    Entry e;
    if (!live()) return 0.0;
    const Context& c = cur();
    switch (param) {
        case kDistanceModel: return c.distance_model;
        case kDopplerFactor: return c.doppler_factor;
        case kDopplerVelocity: return c.doppler_velocity;
        case kSpeedOfSound: return c.speed_of_sound;
        default: fail(kInvalidEnum); return 0.0;
    }
}

int GetError() {
    Entry e;
    World& w = W();
    int err = w.error;
    w.error = kNoError;
    return err;
}

void Reset() {
    Entry e;
    World& w = W();
    dropDevice();
    w.device = nullptr;
    w.manual_rate = 0.0;
    w.manual_frames = 0;
    w.next_name = kFirstName;
    w.error = w.alc_error = kNoError;
    w.notifications.clear();
    w.buffers_filled = w.frames_loaded = w.plays = 0;
    w.stalls = w.revivals = 0;
    g_law.store(-1, std::memory_order_relaxed);
    // The null buffer is the process's on the framework; on a device every
    // app is a process of its own, so the next guest finds it as a new launch
    // does: not yet a buffer, and empty.
    g_buffer_made.store(false, std::memory_order_relaxed);
    giveBack(g_null_buffer.sound);
    g_null_buffer = Buffer{};
    // So are the buffers, which outlive a device's close as the framework's
    // do (see dropDevice), and not a guest.
    for (auto& [name, b] : w.buffers) giveBack(b.sound);
    w.buffers.clear();
    if (mixerMade()) ios32_almix_pump(mix());
    // The session awaited the guest that ended; the next is a new launch, and
    // an end of an interruption answered before it is not its to await. An
    // interruption the system has not ended, and the background, are the
    // process's and stay.
    w.awaiting = false;
    ++w.session;
}

// ---- the system's side, for the bridge and for m32run

void Notify(SystemEvent event) { queueSystem(event, 0, hostNow()); }

void SystemEventsDrain() {
    dispatch_sync(systemQueue(), ^{
                  });
}

// On the guest's thread, at once: the guest goes on to make its context
// current and expects to be heard by then. When is kept: a beginning told
// before it and answered after it is over. A start refused here the engine
// tries again by itself.
void SessionActivated() {
    Entry e;
    World& w = W();
    w.activated = hostNow();
    w.interrupted = w.awaiting = false;
    w.start_refused = false;
    if (noticeStop() || w.stalled) revive(true);
    if (w.start_refused && w.engine && !w.background) scheduleRetry(false);
}

// Without the lock, as the system stops it: whatever a guest thread is doing
// inside this file at that moment it goes on doing.
void StopEngineAsTheSystemWould(bool flush) {
    AVAudioEngine* engine = nil;
    {
        Entry e;
        engine = [W().engine retain];
    }
    if (flush) [engine stop];
    else [engine pause];
    [engine release];
}

void PostConfigurationChange() {
    AVAudioEngine* engine = nil;
    {
        Entry e;
        engine = [W().engine retain];
    }
    if (engine)
        [[NSNotificationCenter defaultCenter] postNotificationName:AVAudioEngineConfigurationChangeNotification
                                                            object:engine];
    [engine release];
}

bool EngineRunning() {
    Entry e;
    return W().engine && W().engine.isRunning;
}

void RefuseStartsForTesting(bool on) {
    Entry e;
    W().refuse_starts = on;
}

void StartsTried(uint64_t* all, uint64_t* by_guests) {
    Entry e;
    *all = W().starts_tried;
    *by_guests = W().guest_starts_tried;
}

void SetStartHoldForTesting(double seconds) {
    Entry e;
    W().start_hold = seconds > 0 ? seconds : 0.5;
    W().retry_after = W().start_hold;
}

void SystemAnswers(uint64_t* answered, uint64_t* elsewhere) {
    Entry e;
    *answered = W().answers;
    *elsewhere = W().answers_elsewhere;
}

void OnHandedBackForTesting(void (*hook)()) {
    Entry e;
    W().on_handed_back = hook;
}

void DelaySystemQueueForTesting(int ms) {
    dispatch_async(systemQueue(), ^{
      usleep(static_cast<useconds_t>(ms) * 1000);
    });
}

int VoicesRendering() {
    Entry e;
    return (int)ios32_almix_rendering(mix());
}

size_t HandoverHeld() {
    Entry e;
    ios32_almix_collect(mix());
    return ios32_almix_held(mix());
}

float SourcePan(unsigned source) {
    Entry e;
    auto it = W().sources.find(source);
    return it == W().sources.end() ? NAN : it->second.place;
}

void TapStart() {
    Entry e;
    ios32_almix_tap(mix(), true);
}

void TapStop() {
    Entry e;
    ios32_almix_tap(mix(), false);
}

size_t TapTake(std::vector<float>* lr, double* rate, int64_t* first) {
    Entry e;
    lr->clear();
    uint64_t at = 0;
    bool any = false;
    for (;;) {
        float chunk[4096 * 2];
        uint64_t f = 0;
        size_t lost = 0;
        const size_t n = ios32_almix_tap_take(mix(), chunk, 4096, &f, &lost);
        if (!n) break;
        if (!any) at = f;
        any = true;
        lr->insert(lr->end(), chunk, chunk + n * 2);
    }
    *rate = W().output_rate > 0 ? W().output_rate : W().hardware_rate;
    *first = any ? (int64_t)at : -1;
    return lr->size() / 2;
}

int64_t MixerTimeNow() {
    Entry e;
    return (int64_t)ios32_almix_frames(mix());
}

bool SetManualRenderingForTesting(double rate, unsigned frames) {
    Entry e;
    World& w = W();
    if (w.engine) return false;
    w.manual_rate = rate > 0 ? rate : 0.0;
    w.manual_frames = frames;
    return true;
}

bool RenderForTesting(unsigned frames, float* left, float* right) {
    Entry e;
    World& w = W();
    if (!w.engine || !(w.manual_rate > 0) || frames > w.manual_frames || !w.engine.isRunning) return false;
    AVAudioPCMBuffer* buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:w.engine.manualRenderingFormat
                                                          frameCapacity:frames];
    NSError* err = nil;
    const AVAudioEngineManualRenderingStatus st = [w.engine renderOffline:frames toBuffer:buf error:&err];
    const bool ok = st == AVAudioEngineManualRenderingStatusSuccess && buf.frameLength == frames &&
                    buf.floatChannelData && buf.format.channelCount >= 2;
    if (ok) {
        memcpy(left, buf.floatChannelData[0], frames * sizeof(float));
        memcpy(right, buf.floatChannelData[1], frames * sizeof(float));
    }
    [buf release];
    return ok;
}

void SetIOSLawForTesting(int ios) {
    Entry e;
    g_law.store(ios < 0 ? -1 : ios != 0, std::memory_order_relaxed);
    for (auto& [name, s] : W().sources) applyHeard(s);
}

void HeardForTesting(unsigned source, float* left, float* right, float* rate) {
    Entry e;
    auto it = W().sources.find(source);
    if (it == W().sources.end()) {
        *left = *right = *rate = NAN;
        return;
    }
    const Heard h = heardOf(it->second);
    // The listener's gain is the mixer's master gain.
    const float listener = it->second.context ? it->second.context->listener.heard : 1.0f;
    *left = h.left * listener;
    *right = h.right * listener;
    *rate = h.rate;
}

void Report() {
    Entry e;
    World& w = W();
    if (!w.buffers_filled && !w.plays) return;
    NSLog(@"ios32:   audio engine: %llu sounds loaded (%llu frames), %llu "
          @"played, %zu sources, %llu stalls, %llu revivals",
          (unsigned long long)w.buffers_filled,
          (unsigned long long)w.frames_loaded, (unsigned long long)w.plays,
          w.sources.size(), (unsigned long long)w.stalls, (unsigned long long)w.revivals);
}

#endif  // IOS32_HAVE_AVAUDIO

}  // namespace ios32::alengine
