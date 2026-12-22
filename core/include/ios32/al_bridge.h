// OpenAL entry points.
//
// Separate from the GL bridge for the same reason that one is separate from
// the Objective-C bridge: the translation problem has its own shape. Almost
// every AL value is a 32-bit name that crosses unchanged; the exception is the
// ALC layer, whose device and context handles are host pointers that do not
// fit in a guest register.
#pragma once

#include <cstdint>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/guest_memory.h"

namespace ios32 {

class AlBridge {
public:
    // Returns false if `sym` is not an OpenAL entry point.
    bool call(const std::string& sym, Interpreter& interpreter, GuestMemory& memory,
              std::string* err);

    uint64_t calls() const { return calls_; }

    // Which implementation answers, for the whole process. Set from the
    // launcher's setting before a session starts; see al_engine.h for why
    // there is a choice at all.
    static void useEngineBackend(bool on);
    static bool engineBackend();

    // Everything the guest made, given back as its session ends: every source
    // stopped and deleted, every buffer deleted, every context destroyed and
    // every device closed.
    //
    // A guest's own clean-up cannot be relied on to do it. One deletes its
    // sources and buffers in applicationWillTerminate: -- after making no
    // context current on its way through applicationWillResignActive:, so every
    // one of those deletes fails with AL_INVALID_OPERATION. On a phone the
    // process then exits; here it goes on to the next app, with its decoded
    // sound still in OpenAL's buffers, and the same again the next time the
    // app is played.
    void teardown();

private:
    // ALCdevice*/ALCcontext* are host pointers. The guest only ever hands them
    // back to us, so they are represented by an index into this table tagged
    // into a range no guest allocation can produce.
    static constexpr uint32_t kHandleBase = 0xA1C00000u;
    uint32_t token(void* p);
    void* handle(uint32_t tok) const;

    uint64_t calls_ = 0;
    std::string last_;
    // The error the attribution in call() read out of OpenAL, which is the
    // guest's: its next alGetError is answered with it.
    int held_error_ = 0;
    // Whether that error was raised with no context current. Such an error is
    // nobody's: it is dropped when a context becomes current. See
    // _alcMakeContextCurrent.
    bool held_without_context_ = false;
    std::vector<void*> handles_;

    // What teardown gives back. Names are added once OpenAL says they exist
    // and dropped once it says they do not, so a failed generate or a delete
    // the guest made itself leaves nothing here.
    std::vector<void*> devices_;
    std::vector<void*> contexts_;
    // The contexts among them the guest has not destroyed: what
    // alcMakeContextCurrent may be handed. See _alcMakeContextCurrent.
    std::unordered_set<void*> live_contexts_;
    // The device each of those was made on: closing a device destroys the
    // contexts on it, and they are no longer live then. See _alcCloseDevice.
    std::unordered_map<void*, void*> context_device_;
    // The contexts among them that have been made current: the framework
    // leaves such a context's render notification on its device until the
    // context is followed by no context, and one destroyed with it still
    // there is written to after it is freed. See _alcDestroyContext.
    std::unordered_set<void*> visited_contexts_;
    // The ALC error a refusal of this side's left for the guest's next
    // alcGetError, and how many refusals there have been.
    int alc_error_ = 0;
    uint64_t refused_contexts_ = 0;
    std::unordered_set<uint32_t> buffers_;
    // Sources, each under the context it was made in: a source is a name in
    // that context only, and goes when it goes. See _alcDestroyContext.
    std::unordered_map<void*, std::unordered_set<uint32_t>> sources_;
    // Capture devices, each with the bytes one frame of its format takes,
    // which is what alcCaptureSamples' count is measured in.
    struct CaptureDevice {
        void* device;
        uint32_t frame;
    };
    std::vector<CaptureDevice> capture_devices_;

    // What the framework's mixer put out, with IOS32_ALPEAK: Apple's output
    // capturer started once a context is current, drained as calls go by,
    // and its loudest sample and frame count said at teardown. A muted crawl
    // is checked by ear otherwise -- and a listener gain of zero the
    // framework ignored went unheard here until a person stopped the launcher.
    void drainHeard();
    bool hearing_ = false, heard_any_ = false;
    void* heard_context_ = nullptr;
    uint64_t heard_frames_ = 0;
    int heard_peak_ = 0;
};

}  // namespace ios32
