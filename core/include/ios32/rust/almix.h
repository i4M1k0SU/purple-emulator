// The Rust core's C ABI: the mixer the AVAudioEngine OpenAL renders through
// (rust/crates/ios32-almix; see its lib.rs for the design).
//
// core/src/al_engine.mm decides what every OpenAL call answers and what each
// source should sound like; this mixes every playing source into the output
// inside each render cycle. Two handles, one a side: the API side's, used
// under al_engine.mm's lock by one thread at a time, and the render side's,
// used on the output unit's thread by the AVAudioSourceNode's render block.
// The render side never allocates, frees, locks, logs or waits. Commands --
// start, queue, seek, pause, resume, looping, release -- are taken up at the
// start of the next render; until then a voice says what it said. When nothing
// renders, ios32_almix_pump applies them at once.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Ios32AlmixApi Ios32AlmixApi;
typedef struct Ios32AlmixRender Ios32AlmixRender;
typedef struct Ios32AlmixSound Ios32AlmixSound;

// What a voice is doing, as the render side last said.
typedef enum Ios32AlmixMode {
    IOS32_ALMIX_IDLE = 0,
    IOS32_ALMIX_PLAYING = 1,
    IOS32_ALMIX_PAUSED = 2,
    // It played its queue to the end and does not loop.
    IOS32_ALMIX_ENDED = 3,
} Ios32AlmixMode;

// A voice as the render side last said: the play of its source it is, what
// it is doing, the entry of its queue it is on (counted from the first ever
// queued, as the start numbered them) and the frame in it.
typedef struct Ios32AlmixVoice {
    uint64_t play;
    Ios32AlmixMode mode;
    uint64_t entry;
    uint64_t frame;
} Ios32AlmixVoice;

// An event the render side told, for delivering source notifications (not
// read yet): kind 1 a buffer processed, 2 a looping queue gone round, 3 the
// voice played out.
typedef struct Ios32AlmixEvent {
    uint32_t voice;
    uint32_t kind;
    uint64_t play;
    uint64_t entry;
} Ios32AlmixEvent;

// A new mixer, its two sides written to `api` and `render`.
bool ios32_almix_new(Ios32AlmixApi** api, Ios32AlmixRender** render);

// A buffer's sound, copied from the guest's bytes as they are: `sample_bytes`
// 1 (unsigned 8-bit), 2 (16-bit) or 4 (float), `channels` 1 or 2, whole frames
// only. `heard` false makes one a queue passes over at once. Null for a size
// of sample that is none of those.
Ios32AlmixSound* ios32_almix_sound_new(uint32_t sample_bytes, uint32_t channels, const uint8_t* data,
                                       size_t bytes, bool heard);
// Given back: freed once nothing the render side holds can reach it. No queue
// made after this names it.
void ios32_almix_sound_release(Ios32AlmixApi* api, Ios32AlmixSound* sound);
uint64_t ios32_almix_sound_frames(const Ios32AlmixSound* sound);

// A free voice, or -1. Never one still falling silent from its release.
int32_t ios32_almix_claim(Ios32AlmixApi* api);
// Its two sides' gains, its rate (pitch and Doppler shift as heard) and its
// first buffer's rate: read at a render's start and ramped to.
void ios32_almix_params(Ios32AlmixApi* api, uint32_t voice, float left, float right, float rate,
                        float own_rate);
// Started: `count` sounds (null for one nothing of is heard), the first
// numbered `head`, from entry `entry` and its frame `frame`.
void ios32_almix_start(Ios32AlmixApi* api, uint32_t voice, uint64_t play, const Ios32AlmixSound* const* entries,
                       size_t count, uint64_t head, uint64_t entry, uint64_t frame, bool looping);
// The voice's queue as it now stands.
void ios32_almix_queue(Ios32AlmixApi* api, uint32_t voice, const Ios32AlmixSound* const* entries, size_t count,
                       uint64_t head);
void ios32_almix_seek(Ios32AlmixApi* api, uint32_t voice, uint64_t entry, uint64_t frame);
// Fallen silent, then standing at `entry` and `frame`.
void ios32_almix_pause(Ios32AlmixApi* api, uint32_t voice, uint64_t entry, uint64_t frame);
void ios32_almix_resume(Ios32AlmixApi* api, uint32_t voice);
void ios32_almix_looping(Ios32AlmixApi* api, uint32_t voice, bool on);
// Let go: it falls silent, and is free once it has.
void ios32_almix_release(Ios32AlmixApi* api, uint32_t voice);
// What the voice last said. False for a voice that is none.
bool ios32_almix_read(Ios32AlmixApi* api, uint32_t voice, Ios32AlmixVoice* out);

// The gain everything is heard at (the listener's), and the rate the host
// renders at.
void ios32_almix_master(Ios32AlmixApi* api, float gain);
void ios32_almix_output_rate(Ios32AlmixApi* api, double rate);
// Every command sent applied now, with no time passing: for when nothing
// renders.
void ios32_almix_pump(Ios32AlmixApi* api);
// What the render side is done with, freed.
void ios32_almix_collect(Ios32AlmixApi* api);
// Queues and things waiting to be freed the API side holds; voices playing
// as of the last render or pump; frames rendered; commands not yet taken up.
size_t ios32_almix_held(Ios32AlmixApi* api);
uint32_t ios32_almix_rendering(Ios32AlmixApi* api);
uint64_t ios32_almix_frames(Ios32AlmixApi* api);
uint64_t ios32_almix_pending(Ios32AlmixApi* api);
// A tap on the output, after the master gain, for m32run --alsound.
void ios32_almix_tap(Ios32AlmixApi* api, bool on);
size_t ios32_almix_tap_take(Ios32AlmixApi* api, float* lr, size_t max_frames, uint64_t* first, size_t* lost);
// Up to `max` events told since the last take.
size_t ios32_almix_events_take(Ios32AlmixApi* api, Ios32AlmixEvent* out, size_t max);

// One cycle into `left` and `right`, `frames` each. False only if nothing
// was mixed into them, so that every sample is zero -- a voice that played out
// or finished falling silent in the cycle has its last frames in it -- and a
// null `render` writes zeros and is false. Two threads may call it at once (a
// source node made again while the old one renders): one gets silence.
bool ios32_almix_render(const Ios32AlmixRender* render, float* left, float* right, uint32_t frames);

#ifdef __cplusplus
}  // extern "C"
#endif
