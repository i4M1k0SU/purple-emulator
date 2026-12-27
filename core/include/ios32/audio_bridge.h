// CoreAudio entry points: AudioSession, AudioUnit, AudioFile, AudioQueue and
// ExtAudioFile.
//
// Three separate problems live here, which is why they share a file:
//
//   * AudioSession is the pre-iOS-7 C session API. Its symbols still exist in
//     AudioToolbox, but the semantics behind them have moved to
//     AVAudioSession, so it is reimplemented on top of that rather than
//     forwarded.
//   * AudioUnit, AudioFile, AudioQueue and ExtAudioFile are forwarded to the
//     real frameworks. Their handles are host pointers and get tokens, and the
//     structs that carry pointers (AudioBufferList, AURenderCallbackStruct,
//     AudioQueueBuffer) have different layouts at 32 and 64 bits, so those are
//     rebuilt rather than aliased.
#pragma once

#include <cstdint>
#include <map>
#include <mutex>
#include <functional>
#include <string>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/guest_memory.h"

struct AudioStreamBasicDescription;
struct AudioStreamPacketDescription;

namespace ios32 {

// The packet descriptions of a buffer of `filled` bytes that name bytes the
// buffer holds, moved to the front of `descs` in their order; answers how
// many. One of no bytes, or that starts before the buffer or ends after what
// was filled, is dropped. See the definition for why none of those may reach
// an audio queue.
uint32_t keepPlayablePackets(AudioStreamPacketDescription* descs, uint32_t count,
                             uint32_t filled);

// A packed linear PCM description whose frame size is not its channels times
// its sample size, put right by the packed rule, and one packet made one
// frame; true when it changed it. Today's CoreAudio refuses the inconsistent
// one with 'fmt?' and the many-frame packet with -50, and so does iOS 9.
bool normalisePackedPCM(AudioStreamBasicDescription& f);

// A linear PCM description of no sample rate given iOS 9's 44100; true when
// it filled the rate in. See the definition.
bool giveQueueItsRate(AudioStreamBasicDescription& f);

// A packed linear PCM description of no sample size given the one its frame
// says; true when it filled it in. ExtAudioFile's client format goes through
// it. See the definition.
bool givePackedPCMItsSampleSize(AudioStreamBasicDescription& f);

// An AudioSession property's size to a 32-bit caller, or 0 for an identifier
// iOS 9's AudioSession.h does not define (the device's 'pty?').
uint32_t audioSessionPropertyGuestSize(uint32_t id);

// The sample rate an iPhone 5 on iOS 9 runs its hardware at for a session,
// as the current rate -- 'chsr', -[AVAudioSession sampleRate] -- says it. See
// the definitions. Whether a category of the C API's records ('reca',
// 'plar'); the rate while a session is active in `category` and prefers
// `preferred` (0, none); and the rate the hardware is left at when that
// session is let go.
bool audioSessionCategoryRecords(uint32_t category);
double audioSessionActiveRate(double preferred, uint32_t category);
double audioSessionRateLetGo(double preferred, uint32_t category);

// The status AudioServicesCreateSystemSoundID hands the guest for the
// framework's: -1500 for any refusal, as the device says.
int32_t systemSoundStatus(int32_t st);

// Whether a file's first bytes are an Ogg page's, which iOS 9's AudioFile
// does not read ('typ?').
bool audioBytesAreOgg(const uint8_t* head, size_t n);

// Whether a property of an audio file answers with a CoreFoundation
// reference its caller is to release: the info dictionary and the album
// artwork. A reference is four bytes to the guest and eight here.
bool audioFilePropertyIsReference(uint32_t property);
// The same of the two askers that have no file: AudioFileGetGlobalInfo (a
// file type's name, and the lists of extensions, UTIs and MIME types) and
// AudioFormatGetProperty (a format's or a channel layout's name, an ID3 tag
// as a dictionary).
bool audioFileGlobalInfoIsReference(uint32_t property);
bool audioFormatPropertyIsReference(uint32_t property);
// And the global info properties whose *specifier* is a reference: the
// types for an extension, a UTI or a MIME type, each asked with a CFStringRef.
bool audioFileGlobalInfoSpecifierIsReference(uint32_t property);

// One such property, asked as a 32-bit caller asks it. `asked` is the size
// the caller gave, which has to be a pointer of its own -- four, or the
// answer is kAudioFileBadPropertySizeError as a device's is -- and `get` is
// the framework's own call, made with a pointer of this side's. On noErr
// `*ref` is what the property copied, the caller's to release. See the
// definition.
int audioReferenceAtGuestWidth(uint32_t asked,
                               const std::function<int(uint32_t* size, void* data)>& get,
                               const void** ref);

// The properties of an audio file or a file stream whose data is items laid
// out otherwise in the guest: the frame-and-packet translations (twenty
// bytes to the guest, twenty-four here) and the format list (forty-four
// bytes an item to the guest, forty-eight here). True for one of those, with
// the guest's width of an item and this side's.
bool audioPropertyItemWidths(uint32_t property, uint32_t* guest, uint32_t* host);
// Items of one width into a buffer of items of another, as many whole ones
// as both sizes hold; the members are at the same offsets on both sides.
// Answers how many were copied.
uint32_t audioPropertyItemsCopy(const uint8_t* from, uint32_t from_size, uint32_t from_width,
                                uint8_t* to, uint32_t to_size, uint32_t to_width);

class ObjCBridge;
class GuestHeap;

// How much audio is kept ready ahead of the speaker, in milliseconds.
//
// Not a tuning constant but the audible latency itself: what the render
// callback has queued is exactly how far the sound lags the guest's play
// cursor (see pumpChannel, which says why the lag is wanted rather than
// merely tolerated). So it is the launcher's to choose -- a rhythm game whose
// chart was written against the era's start-up delay wants the shallow
// default, and an app that runs its queue dry at a scene change wants the
// room -- and the choice arrives here at each launch.
//
// Called before the guest's first pump, from the launch path. Out of range is
// clamped to [10, 1000] rather than refused: the number comes from a picker
// and there is nothing to report it to.
//
// IOS32_AQUEUE wins over anything set here, as the environment does for every
// other knob in this emulator: calibration is done by launching with a number,
// and a measurement whose depth depended on what the picker was left on would
// be no measurement.
void audioSetQueueDepthMs(long ms);

// Whether the guest's vibration becomes a Taptic tap.
//
// A guest of this era asks for feedback the only way it could:
// AudioServicesPlaySystemSound with the vibrate id, which on a 2009 phone was
// a coarse motor buzz and is the same buzz today. The phone it runs on now has
// a Taptic Engine. Off by default -- the buzz is what the app asked for and
// what its author heard -- and on for anyone who would rather have the tap.
void audioSetTapticFeedback(bool on);
bool audioTapticFeedback();

// What the queue will actually be filled to -- the setting, or the
// environment's override of it. For whoever wants to say so in a log.
long audioQueueDepthMs();

// The stream format one input of an audio unit has, as the unit says it.
struct UnitFormat {
    double sample_rate = 0.0;
    uint32_t format_id = 0, flags = 0, bytes_per_frame = 0, channels = 0, bits = 0;
    // kAudioFormatFlagIsNonInterleaved: a buffer per channel.
    bool planar() const;
    // Anything but linear PCM.
    bool compressed() const;
};
// Asks the unit. False where it does not answer, or answers no frame size.
bool unitInputFormat(void* unit, uint32_t element, UnitFormat* out);

// The packets of a compressed format made samples of, for an input of a
// converter unit that the guest feeds packets.
//
// The AUConverter of the systems these guests were written for took a
// compressed format on its input -- an engine of iPhone OS 2 and 3 plays its
// effects that way, IMA4 -- and asked the callback there for packets. Today's
// takes linear PCM alone: -10868, kAudioUnitErr_FormatNotSupported, from the
// simulator's and from an iPad's on iOS 16. So the unit is given the samples
// the packets hold, 16-bit and interleaved at the packets' own rate, and the
// guest's packets are decoded on their way to it.
class PacketDecoder {
public:
    // For the AudioStreamBasicDescription at `format`, as the guest set it.
    // Null for linear PCM, for a format whose packets are not all of one size
    // -- those come with descriptions a render callback has nowhere to put --
    // and for one the system decodes no longer.
    static std::unique_ptr<PacketDecoder> make(const void* format);
    ~PacketDecoder();
    PacketDecoder(const PacketDecoder&) = delete;
    PacketDecoder& operator=(const PacketDecoder&) = delete;

    uint32_t packetBytes() const;
    uint32_t packetFrames() const;
    uint32_t channels() const;
    double sampleRate() const;
    // The guest's own description, which is what the input says its format is.
    const void* format() const;
    // Gives the samples' format to that input of the unit; the unit's status.
    int giveTo(void* unit, uint32_t element) const;
    // The whole packets of `bytes` decoded, in place of what `samples` held.
    void decode(const uint8_t* packets, size_t bytes, std::vector<uint8_t>* samples);

private:
    PacketDecoder();
    struct State;
    std::unique_ptr<State> state_;
};
// Whether a unit is the converter unit, the one that took such a format.
bool unitIsConverter(void* unit);
// Whether a render channel takes its format from its unit where the guest set
// none (AudioBridge::syncChannelFormat). IOS32_UNIT_FORMAT_SYNC=0 is no.
bool unitFormatSyncOn();

// The rate input 0 of an output unit starts at for the guest: the one the
// guest's session runs at, which 'chsr' and -[AVAudioSession sampleRate] say
// (AudioBridge::guestSessionRate), and not the host's. A guest that sets no
// format on its output unit and makes its sound at 'chsr' was played at the
// rate the host's unit came with -- 48000 on today's phones, where 'chsr'
// says 44100 -- and so off pitch. The unit is given that rate, the rest of
// its format as it comes, and the host's unit converts. A format the guest
// sets itself replaces it as it replaces any other. See
// AudioBridge::giveStartingFormat and IOS32_UNIT_SESSION_RATE.
//
// Whether a guest's output units are given it: IOS32_UNIT_SESSION_RATE=0 is
// no.
bool unitSessionRateOn();
// The I/O buffer the hardware takes for the one a session prefers, in frames
// at the rate it runs at: the power of two the preference is nearest to, from
// 32 to 4096, and 1024 where nothing is preferred. An iPhone 5 on iOS 9 with
// no preference runs at 1024 (0.02322 s at 44100;
// tests/data/device_remoteio_iphone5_ios9.txt), and the nearest power is what
// an iPad on iOS 16 answered each of twenty-four preferences with
// (tests/data/device_iobuffer_ipad_ios16.txt).
uint32_t audioIoFrames(double preferred_seconds, double rate);
// And what an input at `rate` is asked for when the hardware, at
// `session_rate`, asks for `io_frames`.
uint32_t audioSliceOfIo(uint32_t io_frames, double session_rate, double rate);

// Whether a unit is an output unit that meets the hardware: any but the
// generic one, which meets none.
bool outputUnitMeetsHardware(void* unit);
// Whether a scope and a bus of such a unit are the hardware's side: what bus 0
// puts out and what bus 1 takes in.
bool isHardwareSide(uint32_t scope, uint32_t element);
// Gives `rate` to input 0 of such a unit, keeping the rest of the format it
// has; false, and the unit's status where it refused, for a unit that is
// not one or would not take it.
bool giveUnitSessionRate(void* unit, double rate, int* status);

// The stream format an output unit came with on iPhone OS 2. Three codebases
// of that SDK write 32-bit 8.24 samples, a buffer per channel, into an output
// unit they set no format on: that was the format the unit came with, the
// AudioUnit canonical one of the day, and today's comes with Float32. For a
// guest of that SDK an output unit is given the old format when it is made,
// on input 0, so that what the guest reads off it and what the host takes
// from it are what they were -- at the rate input 0 has, the session's
// (giveUnitSessionRate, given first). A format the guest sets itself
// replaces it as it replaces any other. See AudioBridge::giveStartingFormat,
// setGuestCanonicalUnitEra and IOS32_ERA_AU_FORMAT.
constexpr uint32_t kEraUnitFormatFlags = 0xC2C;
// Whether this guest's output units are given it.
bool eraUnitFormatOn();
// Gives it to an output unit; false, and the unit's status where it refused,
// for a unit that is not one or would not take it.
bool giveUnitEraFormat(void* unit, int* status);

class AudioBridge {
public:
    // Returns false if `sym` is not a CoreAudio entry point this handles.
    bool call(const std::string& sym, Interpreter& interpreter, GuestMemory& memory,
              ObjCBridge& objc, GuestHeap& heap, std::string* err);

    uint64_t calls() const { return calls_; }

    // See the definition: true when a vibrate request was answered with a tap.
    bool playAsTaptic(uint32_t sound);
    // A system sound's completion, which is a guest function; see
    // _AudioServicesAddSystemSoundCompletion.
    struct SoundCompletion {
        ObjCBridge* bridge = nullptr;
        uint32_t fn = 0;
        uint32_t data = 0;
    };
    std::map<uint32_t, SoundCompletion> sound_completions_;
    // Render callbacks the guest installed but that are answered with silence.
    uint32_t silencedCallbacks() const { return silenced_; }

    // Runs the guest's render callback ahead of time, from the frame loop.
    //
    // CoreAudio calls a render callback on its own real-time thread, and guest
    // code cannot run there: there is one register file and one live context.
    // So the guest is asked for audio where it is safe to ask -- between
    // callbacks, on the thread that already owns the guest -- and what it
    // produces is queued. The real-time callback then only copies bytes.
    void pumpRender(ObjCBridge& objc, GuestMemory& memory, GuestHeap& heap);
    // Whether a queue is holding a finished buffer the guest has not been told
    // about. Asked by the main thread's idle pump before it decides how hard
    // to try for the guest turn: a buffer that waits is a track that stops.
    bool queuesWantService();

    // Same counters answer for both ways audio leaves the guest, because they
    // are asking the same question: an AudioQueue buffer the guest filled and
    // handed over is produced audio exactly as a render callback's slice is.
    struct RenderStats {
        uint64_t produced = 0;   // frames handed over by the guest
        uint64_t consumed = 0;   // frames taken by CoreAudio
        uint64_t underruns = 0;  // callbacks that found the queue short
        uint64_t nonzero = 0;    // bytes the guest actually put samples in
        uint64_t railed = 0;     // slices holding a long full-scale run
        // The guest's own dropout, which `underruns` above cannot see: the
        // ring is fed whatever the render callback left behind, so a starved
        // guest mixer keeps it full of silence and never misses a deadline.
        uint64_t slices = 0;         // refill slices asked of the guest
        uint64_t silent_slices = 0;  // of those, the ones with no sample in them
        uint64_t gaps = 0;           // silent stretches with audio either side
        uint64_t gap_slices = 0;     // silent slices inside those stretches
        uint64_t worst_gap_ms = 0;   // the longest of them
        // Empty slices the ring did not have to accept, because it still held
        // audio to play while the guest caught up. These are the gaps that were
        // not made; `gaps` above counts the ones that were.
        uint64_t held = 0;
        // What the ear hears when nothing at all is missing.
        //
        // A mixer whose decode is behind does not always go quiet: CRI's plays
        // its last block again, and a stream that does not advance is heard as
        // music running slow with a seam at every repeat. None of the counters
        // above can see that -- the slice is full, the ring is fed, no deadline
        // is missed -- so the block is compared with the one in front of it.
        // Measured on a guest: four of these a second on the phone and none
        // at all on a Mac.
        uint64_t repeats = 0;        // blocks identical to the one before
        uint64_t repeat_runs = 0;    // ...and how many separate stretches
        // Slices asked for later than the ring wanted them, because a guest
        // thread the slice before had woken had not yet answered it; and of
        // those, the ones asked for once a slice's length had gone by with
        // the thread still running. See the settle in pumpChannel.
        uint64_t settle_waits = 0;
        uint64_t settle_lapsed = 0;
        // Of the waits, those made inside the pump with the turn lent; of
        // those, the ones the answer ended and the ones that ran out and held
        // waiting off; and what they cost the pumping thread, in all and at
        // worst. See ObjCBridge::settleBeforeSlice.
        uint64_t settle_pump_waits = 0;
        uint64_t settle_pump_answered = 0;
        uint64_t settle_pump_holds = 0;
        double settle_pump_wait_ms = 0.0;
        double settle_pump_wait_worst_ms = 0.0;
        int32_t peak = 0;        // loudest 16-bit sample seen
        // The AudioQueue hand-back, which none of the above can see. A queue
        // that plays its primed buffers and stops has produced == consumed and
        // no underrun, because from the ring's side nothing went wrong: what
        // failed is the guest never being asked for more.
        uint64_t queue_pumps = 0;      // times the finished lists were drained
        uint64_t queue_delivered = 0;  // buffers handed back to the guest
        uint64_t queue_orphaned = 0;   // ...and ones with nowhere to go
    };
    RenderStats renderStats() const;
    // A line for each mixer input played at a rate other than one, which the
    // totals above cannot single out: such an input is pulled faster or slower
    // than every other, and whether it ran short is a question about it alone.
    std::vector<std::string> rateInputReport() const;

    // Silences everything this bridge started, for a session that is ending.
    // An output unit belongs to CoreAudio's real-time thread rather than to
    // the guest, so it keeps running -- and keeps pulling a render callback
    // into a bridge that has stopped answering -- until it is told otherwise.
    void stop();

    // The guest's audio session, which its C API and its sends to
    // AVAudioSession answer alike, as iOS 9 does. See the definitions.
    //
    // Made by AudioSessionInitialize, or by the guest's +[AVAudioSession
    // sharedInstance], of which ObjCBridge tells it once the send has
    // answered.
    void sessionMade();
    // What the C API answers before it reads or writes a property: '!ini'
    // until the session is made, 'pty?' for no property of the SDK's, and 0
    // to go on.
    uint32_t sessionRefusal(uint32_t id) const;
    // The rate the guest prefers -- 'hwsr', -preferredSampleRate -- which
    // reads 0 until it prefers one and goes no further: the host session's
    // preferences are the launcher's.
    void preferGuestRate(double rate);
    // The I/O buffer the guest prefers, in seconds, by the C API's 'iobd' or
    // -setPreferredIOBufferDuration:error:, and what it reads back; how many
    // frames the hardware of its session then takes at a time
    // (audioIoFrames), and how long those last, which 'chbd' and
    // -IOBufferDuration say.
    void preferGuestIoDuration(double seconds) { guest_preferred_io_ = static_cast<float>(seconds); }
    double guestPreferredIoDuration() const { return guest_preferred_io_; }
    uint32_t guestIoFrames() const;
    double guestIoDuration() const;
    double guestPreferredRate() const { return guest_preferred_rate_; }
    // The session made active or let go, by AudioSessionSetActive or by a
    // -setActive: of AVAudioSession's, once it has answered noErr or YES.
    void guestSessionWentActive(bool active);
    // The rate the hardware runs at for the guest's session -- 'chsr',
    // -sampleRate -- which follows the one it prefers, and its category, as
    // an iPhone 5's does.
    double guestSessionRate() const;
    // The two above in a category given rather than the session's own, as
    // m32run --audiosession asks them where there is no session to ask.
    void sessionWentActiveIn(bool active, uint32_t category);
    double sessionRateIn(uint32_t category) const;

    // One per audio unit the guest gave a render callback to. CRI's mixer and
    // its streaming player each get their own, and a single shared queue meant
    // the two units took alternate slices out of one stream: each played every
    // other fragment and together they drained it at twice real time. Public
    // only because the real-time callback reaches one through its refCon.
    struct RenderChannel;

    // One per AudioQueue the guest opened. An AudioQueue tells its owner that a
    // buffer has played by calling back, and that call arrives on CoreAudio's
    // own thread -- the same wall the render callback runs into. So the
    // completion is only *recorded* there and the guest's callback is run later
    // by pumpQueues, on the thread that owns the guest. Public for the same
    // reason RenderChannel is: the callback reaches one through its refCon.
    struct GuestQueue;

    // One per file the guest opened with AudioFileOpenWithCallbacks -- that is,
    // one it reads itself and lets AudioToolbox parse. The read is the other
    // direction to everything else here: CoreAudio calls the guest rather than
    // the guest calling CoreAudio, and it does it synchronously, on the calling
    // thread. Public for the same reason the two above are: the proc reaches
    // one through its inClientData.
    struct GuestFile;

    // And one per stream the guest opened with AudioFileStreamOpen: a file it
    // does not have, being parsed as it arrives. The whole family -- open,
    // parse, seek, get, set, close -- was generated except the open, and the
    // open is the only one that hands over a function pointer, so none of the
    // other five was reachable. Public for the reason above: the two procs
    // reach one through their inClientData.
    struct GuestFileStream;

private:
    // The guest's AudioSessionInitialize interruption listener, and the block
    // that delivers to it. What a game of this era does about a lock is
    // written in there: stop the music at the begin, put the session back and
    // restart it at the end. See observeInterruptions.
    uint32_t session_listener_ = 0;
    uint32_t session_client_data_ = 0;
    // Whether the guest has made something that records -- an input queue,
    // which is the one path here that hands it what the microphone hears.
    // Until it has, a category that records is played as Playback; see
    // AudioSessionSetProperty.
    bool records_ = false;
    // What the C API of the session answers as iOS 9 does. Whether the
    // session is made -- by AudioSessionInitialize, or by the guest's
    // +[AVAudioSession sharedInstance]: before it, AudioSessionGetProperty,
    // AudioSessionGetPropertySize and AudioSessionSetProperty are '!ini',
    // write nothing and change nothing. Whether the guest has made it
    // active. The preferred rate and I/O buffer it set, which read back as
    // it set them and as 0 until it has -- the host session is not asked,
    // its preferences being the launcher's. The category it last set through
    // the C API, read back as it set it while the session is in what that
    // was played as (a recording one is Playback until it records):
    // guest_category_as_ is that category's own code. And the rate the
    // hardware was left at, which is the current rate while the session is
    // not active: 44100 when a process starts. See guestSessionRate.
    bool session_initialised_ = false;
    bool guest_session_active_ = false;
    double guest_preferred_rate_ = 0.0;
    float guest_preferred_io_ = 0.0f;
    uint32_t guest_category_ = 0, guest_category_as_ = 0;
    float guest_rate_let_go_ = 44100.0f;
    // The category of the guest's session, as the C API names it. See the
    // definition.
    uint32_t guestSessionCategory() const;
    void* interruption_observer_ = nullptr;
    void observeInterruptions(ObjCBridge& objc);
    // Only so that the block above does not have to name callGuest's whole
    // signature inside a header-free lambda.
    bool objcCallListener(ObjCBridge& objc, uint32_t state, std::string* err);

    // Opaque CoreAudio handles are host pointers. Same scheme as the AL bridge,
    // in a range of its own so a mixed-up token is caught rather than used.
    static constexpr uint32_t kHandleBase = 0xA0D00000u;
    // The bridge whose opaque table these tokens come out of, remembered on
    // the first call. See AudioBridge::token.
    ObjCBridge* objc_ = nullptr;
    uint32_t token(void* p);
    void* handle(uint32_t tok) const;

    uint64_t calls_ = 0;
    uint64_t queue_pumps_ = 0;
    uint32_t silenced_ = 0;
    std::vector<void*> handles_;
    // Output units the guest started and has not stopped. See stop().
    std::vector<void*> running_units_;

    // The guest's render callbacks and the scratch each is handed. Allocated
    // once in guest memory, because a callback takes an AudioBufferList by
    // pointer and the buffer it points at has to be somewhere the guest can
    // write.
    std::vector<RenderChannel*> channels_;
    // The steady-clock second the pump in progress stops waiting for the
    // threads a render callback woke, all its channels together; 0 until its
    // first wait. See the settle in pumpChannel.
    double settle_until_ = 0.0;
    // Keyed by the unit *and* the input element it feeds. A mixer is one unit
    // with many inputs, and a guest that fills three of them registers three
    // callbacks on the same AudioUnit -- so keying by the unit alone kept the
    // last of them and lost the rest. See channelFor.
    RenderChannel* channelFor(void* unit, uint32_t element);
    // The frames a callback on an input at `rate` is asked for; see the
    // definition.
    uint32_t sliceFrames(double rate) const;
    // Takes the channel's format from its unit, unless the guest set one. See
    // the definition.
    void syncChannelFormat(RenderChannel& c);
    // Output units given the format input 0 starts with for the guest: the
    // guest session's rate (giveUnitSessionRate), and for an iPhone OS 2
    // guest that system's 8.24 (giveUnitEraFormat). Kept so that the unit's
    // global scope is answered with it too and its output scope at its rate,
    // so that the rate is given again when the unit is initialised, and so
    // that a format the guest sets, or a unit connected to its input, takes
    // it away again. See giveStartingFormat.
    std::vector<void*> started_units_;
    bool hasStartingFormat(void* unit) const;
    void dropStartingFormat(void* unit);
    void giveStartingFormat(void* unit, const char* at);
    // The session's rate given again to a unit above, as it is now. See the
    // definition.
    void followSessionRate(void* unit, const char* at);
    void pumpChannel(RenderChannel& ch, ObjCBridge& objc, GuestMemory& memory,
                     GuestHeap& heap);
    void pumpNotifyOnly(RenderChannel& ch, ObjCBridge& objc, GuestMemory& memory,
                        GuestHeap& heap, uint32_t slice_frames);

    // Buffers that have finished playing, given back to the guest to refill.
    void pumpQueues(ObjCBridge& objc, GuestMemory& memory);
    std::vector<GuestQueue*> queues_;
public:
    // A property listener the guest put on an audio unit: CoreAudio calls the
    // host one on its own thread, which only notes the change; pumpQueues
    // calls the guest's (refCon, unit, property, scope, element). Public for
    // the reason the other records are: the host listener reaches one
    // through its refCon.
    struct UnitListener {
        AudioBridge* self = nullptr;
        void* unit = nullptr;
        uint32_t unit_token = 0, property = 0, proc = 0, user = 0;
    };
    struct UnitEvent {
        uint32_t unit_token = 0, property = 0, scope = 0, element = 0, proc = 0, user = 0;
    };
    void noteUnitEvent(const UnitEvent& e);
private:
    std::vector<UnitListener*> unit_listeners_;
    std::mutex unit_events_mu_;
    std::vector<UnitEvent> unit_events_;

    // Files the guest is reading for itself. Held so that AudioFileClose can
    // give back the guest memory behind one, and so that a session that ends
    // with a file still open can close it before the guest it would call back
    // into is gone. See guestFileRead.
    std::vector<GuestFile*> files_;

    // Streams the guest is feeding bytes to. Held for the same two reasons as
    // files_, and for a third: AudioFileStream hands its packets out of a
    // buffer of its own, which is a host address the guest cannot read, so
    // each stream carries guest memory to bounce them through.
    std::vector<GuestFileStream*> streams_;
    GuestFileStream* streamFor(uint32_t tok);

    // The stream format most recently set, applied to a channel when its
    // callback is installed.
    uint32_t bytes_per_frame_ = 4;
    uint32_t channels_per_frame_ = 2;
    double sample_rate_ = 44100.0;
};

}  // namespace ios32
