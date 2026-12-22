// Part of core/host/m32run.cpp: `m32run IMAGE --classes 0 --alinterrupt
// [ROUNDS]`, what the system does to audio, done to the AVAudioEngine OpenAL
// backend (core/src/al_engine.mm, "the system's side"), through the bridge.
//
// macOS has no audio session, so nothing here is the system: the engine is
// stopped as the system stops it -- -[AVAudioEngine stop], which flushes every
// node and calls every completion handler of what it flushed, or -pause --
// and each notification's answer is queued as its observer queues it
// (alengine::Notify, from a thread of its own as AVAudioSession's or
// AVFAudio's would be, or from this one for the app's, which UIKit posts on
// the main thread); the change of configuration is posted for real, through
// NSNotificationCenter, to the observer the engine keeps. The framework has
// no such events to be put through, so this is the engine's alone; what it is
// held to is the framework's rule, measured by m32run --aldiff: a source whose
// context is not rendered stands still, AL_PLAYING, and goes on from there.
//
// Each scenario plays four sources in the current context -- a looping sound,
// a stream of four buffers in its second, a source paused, a source played
// out -- and puts them through one event with one of the era's ways of
// answering it: nothing at all; no context current at the beginning, and at
// the end AudioSessionSetActive(true) and the context current again (here
// before the end is said); that and alcSuspendContext, and alcProcessContext
// at the end (here after); or alcProcessContext alone at the end. The events:
// an interruption with the engine stopped and with it paused; one the other
// thread finds stopped first (nothing it asks starts the engine before the
// notice is answered); one whose end does not say to resume (it waits, through
// an alcProcessContext, for the guest's AudioSessionSetActive); one where the
// app is made active over another app's audio (it waits, until made active
// with none); one whose resumption is refused (no start tried by the guest's
// half second of alcProcessContext); a change of configuration, one the other
// thread finds first, one connecting the mixer again, one whose starts are
// refused (one start in half a second, not one a call), and a second one
// while the sources are handed back (they wait, AL_PLAYING, for the next); the
// media services reset; the background; and a stop nothing announces (heard
// again once the hold for a notice has passed). Then, as
// `interrupt/EVENT, GUEST -- WHAT: ANSWER`: what is read while it lasts, with
// a context current to read it in (still, and where it was); where the loop
// and the stream are 0.2 s after they are heard again (with the clock, counted
// from where they stand as they are heard); the stream's AL_BUFFERS_PROCESSED
// from then until it drains (one at a time from what it was), and when it
// drains (as much later as it had left); the paused source (paused where it
// was, played on from there, and ending as much later as it had left); the
// played-out one (played again while it lasts: playing at its beginning, and
// then stopped, the whole sound); whether the engine runs 0.2 s after; and the
// errors each read leaves (none). The `numbers/` lines say what those were made
// of, for a person. Another thread asks the engine for each source's state,
// processed count and offset, as a guest's sound thread would -- held across
// the stop and the notice where the notice's own path is asked about, and
// across a change of context, which would leave errors. A lock taken the wrong
// way round hangs it, and the check's timeout says so. Where a check must not
// race the half second a question waits after a stop or a refusal, the hold is
// made long for it, and starts are counted, those on the guests' threads apart
// from the engine's own retries. Then four edges of where a source is taken
// off its node and of who may start the engine (see edges()), two sessions
// after an interruption (see newSessions()), and how many of the system's
// answers ran anywhere but the engine's queue.
//
// Then ROUNDS interruptions and ROUNDS new engines with a loop and a stream
// playing, the footprint after each, and what the engine holds for its mixer's
// render side while they play and once the sources are gone. It makes no sound: every buffer is silence
// and the listener's gain is zero. tests/checks/audio.py runs it.
namespace alinterrupt {

using namespace aldiff;
using Clock = std::chrono::steady_clock;

inline double since(Clock::time_point t) {
    return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t).count() / 1000.0;
}

enum class Event {
    kInterruptionStopped,
    kInterruptionPaused,
    kInterruptionNoticedFirst,
    kInterruptionNotResumed,
    kInterruptionOverOtherAudio,
    kInterruptionRefused,
    kConfiguration,
    kConfigurationNoticedFirst,
    kConfigurationNewFormat,
    kConfigurationRefused,
    kConfigurationTwice,
    kReset,
    kBackground,
    kUnannounced,
};
enum class Guest { kNothing, kNoContext, kNoContextSuspended, kProcessOnly };

inline const char* nameOf(Event e) {
    switch (e) {
        case Event::kInterruptionStopped: return "an interruption, the engine stopped";
        case Event::kInterruptionPaused: return "an interruption, the engine paused";
        case Event::kInterruptionNoticedFirst: return "an interruption the other thread notices first";
        case Event::kInterruptionNotResumed: return "an interruption whose end does not say to resume";
        case Event::kInterruptionOverOtherAudio: return "an interruption, the app made active over other audio";
        case Event::kInterruptionRefused: return "an interruption whose resumption is refused";
        case Event::kConfiguration: return "a change of configuration";
        case Event::kConfigurationNoticedFirst: return "a change of configuration the other thread notices first";
        case Event::kConfigurationNewFormat: return "a change of configuration to a new format";
        case Event::kConfigurationRefused: return "a change of configuration whose starts are refused";
        case Event::kConfigurationTwice: return "a second change of configuration while the sources are handed back";
        case Event::kReset: return "the media services reset";
        case Event::kBackground: return "the background";
        case Event::kUnannounced: return "a stop nothing announces";
    }
    return "?";
}
inline const char* nameOf(Guest g) {
    switch (g) {
        case Guest::kNothing: return "the guest doing nothing";
        case Guest::kNoContext: return "no context current, then the session and the context";
        case Guest::kNoContextSuspended: return "no context current and suspended, then the context and process";
        case Guest::kProcessOnly: return "process at the end";
    }
    return "?";
}

// Another thread inside the engine all the while: what a guest's sound
// thread does, asking each source's state, processed count and offset. Each
// round is made holding `mu_`, so hold() returns only once no call is in
// progress.
class Hammer {
public:
    Hammer() : thread_([this] { loop(); }) {}
    ~Hammer() {
        quit_ = true;
        thread_.join();
    }
    void watch(std::vector<uint32_t> names) {
        std::lock_guard<std::mutex> g(mu_);
        names_ = std::move(names);
        on_ = true;
    }
    void hold() {
        std::lock_guard<std::mutex> g(mu_);
        on_ = false;
    }
    void go() {
        std::lock_guard<std::mutex> g(mu_);
        on_ = !names_.empty();
    }
    void forget() {
        std::lock_guard<std::mutex> g(mu_);
        on_ = false;
        names_.clear();
    }
    uint64_t calls() const { return calls_.load(); }

private:
    void loop() {
        while (!quit_) {
            {
                std::lock_guard<std::mutex> g(mu_);
                if (on_)
                    for (uint32_t n : names_) {
                        int v = 0;
                        float f = 0;
                        alengine::GetSourcei(n, kSourceState, &v);
                        alengine::GetSourcei(n, kProcessed, &v);
                        alengine::GetSourcef(n, kSecOffset, &f);
                        calls_ += 3;
                    }
            }
            usleep(1000);
        }
    }
    std::mutex mu_;
    std::vector<uint32_t> names_;
    bool on_ = false;
    std::atomic<bool> quit_{false};
    std::atomic<uint64_t> calls_{0};
    std::thread thread_;
};

// The starts tried so far: all of them, or those on the guests' threads.
inline uint64_t startsTried(bool by_guests) {
    uint64_t all = 0, guests = 0;
    alengine::StartsTried(&all, &guests);
    return by_guests ? guests : all;
}

// Waits for the engine to run, asking it nothing else -- no source is asked
// about, so nothing a guest does starts it -- for at most `ms`.
inline bool runsWithinMs(double ms) {
    const Clock::time_point t = Clock::now();
    while (since(t) < ms) {
        if (alengine::EngineRunning()) return true;
        usleep(5000);
    }
    return alengine::EngineRunning();
}

// On a thread of its own, as the session's notifications and AVFAudio's come.
inline void fromAnotherThread(const std::function<void()>& f) {
    std::thread t(f);
    t.join();
}

// A looping sound's offset against a clock, round the lap.
inline std::string lapClock(double sec, double expected_ms, double lap_ms) {
    double d = std::fmod(sec * 1000.0 - expected_ms, lap_ms);
    if (d > lap_ms / 2) d -= lap_ms;
    if (d < -lap_ms / 2) d += lap_ms;
    return std::fabs(d) <= kClockMs ? "with the clock" : d < 0 ? "behind the clock" : "ahead of the clock";
}

struct Kept {
    uint32_t M = 0, H = 0, L = 0, S = 0;
};

// The probe's stand-in for a second change of configuration arriving while
// revive() hands the sources back: the engine stopped after the first.
inline void stopOnce() {
    alengine::OnHandedBackForTesting(nullptr);
    alengine::StopEngineAsTheSystemWould(true);
}

inline void scenario(Run& r, Hammer& h, const Kept& b, Event ev, Guest g) {
    const std::string k = std::string("interrupt/") + nameOf(ev) + ", " + nameOf(g) + " -- ";
    const uint32_t loop = r.genSource(), stream = r.genSource(), paused = r.genSource(),
                   played = r.genSource();
    r.call("_alSourcei", {loop, kBuffer, b.M});
    r.call("_alSourcei", {loop, kLooping, 1});
    r.queue(stream, {b.H, b.H, b.H, b.H});
    r.call("_alSourcei", {paused, kBuffer, b.M});
    r.call("_alSourcei", {played, kBuffer, b.S});
    for (uint32_t s : {loop, stream, paused, played}) r.call("_alSourcePlay", {s});
    sleepMs(200);
    r.call("_alSourcePause", {paused});
    sleepMs(150);
    r.quiet();
    h.watch({loop, stream, paused, played});
    const float loop0 = secOf(r, loop), stream0 = secOf(r, stream), paused0 = secOf(r, paused);
    const uint32_t processed0 = r.geti(stream, kProcessed);
    const bool interruption = ev == Event::kInterruptionStopped || ev == Event::kInterruptionPaused ||
                              ev == Event::kInterruptionNoticedFirst || ev == Event::kInterruptionNotResumed ||
                              ev == Event::kInterruptionOverOtherAudio || ev == Event::kInterruptionRefused;
    const bool lasts = interruption || ev == Event::kBackground;
    const bool current = g == Guest::kNothing || g == Guest::kProcessOnly;
    // A notice answered by the system's queue is the path asked about, not a
    // question of the other thread's that finds the engine stopped first: it
    // is held across the stop and the notice, but where it is to notice first
    // and where nothing announces the stop.
    const bool noticed = ev == Event::kInterruptionNoticedFirst || ev == Event::kConfigurationNoticedFirst ||
                         ev == Event::kUnannounced;
    if (!noticed) h.hold();
    // The engine waiting off its nodes: not running, the loop and the stream
    // AL_PLAYING and standing still.
    auto waiting = [&] {
        const float l1 = secOf(r, loop), s1 = secOf(r, stream);
        sleepMs(100);
        const float l2 = secOf(r, loop), s2 = secOf(r, stream);
        return std::string(alengine::EngineRunning() ? "the engine running" : "the engine not running") +
               ", the loop " + stateName(r.geti(loop, kSourceState)) + (l1 == l2 ? " still" : " moving") +
               ", the stream " + stateName(r.geti(stream, kSourceState)) + (s1 == s2 ? " still" : " moving");
    };
    auto notify = [](alengine::SystemEvent e) { fromAnotherThread([e] { alengine::Notify(e); }); };

    // The beginning.
    switch (ev) {
        case Event::kInterruptionStopped:
        case Event::kInterruptionPaused:
        case Event::kInterruptionNotResumed:
        case Event::kInterruptionOverOtherAudio:
        case Event::kInterruptionRefused:
            alengine::StopEngineAsTheSystemWould(ev != Event::kInterruptionPaused);
            notify(alengine::SystemEvent::kInterruptionBegan);
            break;
        case Event::kInterruptionNoticedFirst:
        case Event::kConfigurationNoticedFirst: {
            // The other thread finds the stop within a millisecond or two, and
            // nothing it asks starts the engine before the notice is answered:
            // with the hold made long, so that a slow host does not race it,
            // and counted by the starts tried, not by what the engine says.
            alengine::SetStartHoldForTesting(3.0);
            const uint64_t before = startsTried(false);
            alengine::StopEngineAsTheSystemWould(true);
            sleepMs(50);
            if (ev == Event::kInterruptionNoticedFirst) notify(alengine::SystemEvent::kInterruptionBegan);
            else fromAnotherThread([] { alengine::PostConfigurationChange(); });
            alengine::SystemEventsDrain();
            const uint64_t tried = startsTried(false) - before;
            alengine::SetStartHoldForTesting(0);
            r.step(k + "the engine before the notice is answered",
                   ev == Event::kInterruptionNoticedFirst
                       ? (tried ? std::to_string(tried) + " starts tried" : "no start tried")
                       : (tried == 1 ? "one start, the notice's" : std::to_string(tried) + " starts tried"));
            break;
        }
        case Event::kConfiguration:
            alengine::StopEngineAsTheSystemWould(true);
            fromAnotherThread([] { alengine::PostConfigurationChange(); });
            break;
        case Event::kConfigurationNewFormat:
            alengine::StopEngineAsTheSystemWould(true);
            notify(alengine::SystemEvent::kConfigurationChangedNewFormat);
            break;
        case Event::kConfigurationRefused:
            alengine::RefuseStartsForTesting(true);
            alengine::StopEngineAsTheSystemWould(true);
            fromAnotherThread([] { alengine::PostConfigurationChange(); });
            break;
        case Event::kConfigurationTwice:
            // The hold made long, so that the check of the sources waiting
            // below does not race the half second a question waits.
            alengine::SetStartHoldForTesting(3.0);
            alengine::OnHandedBackForTesting(stopOnce);
            alengine::StopEngineAsTheSystemWould(true);
            fromAnotherThread([] { alengine::PostConfigurationChange(); });
            break;
        case Event::kReset:
            notify(alengine::SystemEvent::kMediaServicesReset);
            break;
        case Event::kBackground:
            alengine::Notify(alengine::SystemEvent::kEnteredBackground);
            break;
        case Event::kUnannounced:
            alengine::StopEngineAsTheSystemWould(true);
            break;
    }
    alengine::SystemEventsDrain();
    alengine::OnHandedBackForTesting(nullptr);
    if (lasts && !current) {
        h.hold();
        r.call("_alcMakeContextCurrent", {0});
        if (g == Guest::kNoContextSuspended) r.call("_alcSuspendContext", {r.ctx});
    } else if (!noticed && ev != Event::kConfigurationTwice) {
        h.go();
    }

    // While it lasts, read where a context is current to read it in.
    if (lasts) {
        if (current) {
            auto now = [&] {
                char buf[200];
                snprintf(buf, sizeof buf, "%s %.4f, %s %.4f %u processed, %s %.4f, %s %.4f",
                         stateName(r.geti(loop, kSourceState)).c_str(), secOf(r, loop),
                         stateName(r.geti(stream, kSourceState)).c_str(), secOf(r, stream),
                         r.geti(stream, kProcessed), stateName(r.geti(paused, kSourceState)).c_str(),
                         secOf(r, paused), stateName(r.geti(played, kSourceState)).c_str(), secOf(r, played));
                return std::string(buf);
            };
            const std::string first = now();
            sleepMs(300);
            const std::string second = now();
            const float loop1 = secOf(r, loop), stream1 = secOf(r, stream);
            const uint32_t processed1 = r.geti(stream, kProcessed);
            // Where it stood: within the clock's margin of where it was read
            // before, the stop and its notice coming between.
            auto stood = [](const std::string& c) { return c == "with the clock" ? "where it stood" : "moved"; };
            std::string got = first == second ? "still" : "moving";
            got += std::string(", the loop ") + stateName(r.geti(loop, kSourceState)) + " " +
                   stood(lapClock(loop1, loop0 * 1000.0, 500.0)) + ", the stream " +
                   stateName(r.geti(stream, kSourceState)) + " " + stood(clockOf(stream1, stream0 * 1000.0)) +
                   " with " + (processed1 == processed0 ? "its processed count as it was" : "another processed count") +
                   ", the paused one " + stateName(r.geti(paused, kSourceState)) +
                   (secOf(r, paused) == paused0 ? " where it was" : " moved") + ", the played-out one " +
                   stateName(r.geti(played, kSourceState));
            r.step(k + "while it lasts", got);
            printf("  numbers/%swhile it lasts: before loop %.4f stream %.4f %u; %s | %s\n", k.c_str(), loop0,
                   stream0, processed0, first.c_str(), second.c_str());
            // And a play while it lasts: AL_PLAYING at its beginning, to be
            // heard from there once the engine runs again.
            r.call("_alSourcePlay", {played});
            r.step(k + "the played-out one played again while it lasts",
                   stateName(r.geti(played, kSourceState)) + (secOf(r, played) == 0.0f ? " at its beginning" : " moving"));
        } else {
            sleepMs(300);
        }
    }

    // The end.
    switch (ev) {
        case Event::kInterruptionStopped:
        case Event::kInterruptionPaused:
        case Event::kInterruptionNoticedFirst:
            if (g == Guest::kNoContext) {
                alengine::SessionActivated();
                r.call("_alcMakeContextCurrent", {r.ctx});
                h.go();
                notify(alengine::SystemEvent::kInterruptionEndedResume);
                alengine::SystemEventsDrain();
            } else {
                notify(alengine::SystemEvent::kInterruptionEndedResume);
                alengine::SystemEventsDrain();
                if (g == Guest::kNoContextSuspended) {
                    alengine::SessionActivated();
                    r.call("_alcMakeContextCurrent", {r.ctx});
                    r.call("_alcProcessContext", {r.ctx});
                    h.go();
                } else if (g == Guest::kProcessOnly) {
                    r.call("_alcProcessContext", {r.ctx});
                }
            }
            break;
        case Event::kInterruptionNotResumed:
            // The end does not say to resume, and nothing but the guest's
            // own taking of the session -- not alcProcessContext -- does.
            notify(alengine::SystemEvent::kInterruptionEnded);
            alengine::SystemEventsDrain();
            r.call("_alcProcessContext", {r.ctx});
            r.step(k + "after its end and alcProcessContext", waiting());
            alengine::SessionActivated();
            break;
        case Event::kInterruptionOverOtherAudio:
            // Control Center closed over music the user started there.
            alengine::Notify(alengine::SystemEvent::kBecameActiveOverOtherAudio);
            alengine::SystemEventsDrain();
            r.step(k + "made active over other audio", waiting());
            alengine::Notify(alengine::SystemEvent::kBecameActive);
            alengine::SystemEventsDrain();
            break;
        case Event::kInterruptionRefused: {
            // The end refused its start, as during a call: the session waits,
            // and half a second of a guest's alcProcessContext and questions
            // tries no start -- counted on the guests' threads; the engine's
            // own retry of the end is its queue's. Then starts are let
            // through, nobody asks anything, and the engine's retry starts it.
            alengine::RefuseStartsForTesting(true);
            notify(alengine::SystemEvent::kInterruptionEndedResume);
            alengine::SystemEventsDrain();
            const uint64_t before = startsTried(true);
            for (int i = 0; i < 50; ++i) {
                r.call("_alcProcessContext", {r.ctx});
                r.geti(stream, kSourceState);
                usleep(10000);
            }
            const uint64_t tried = startsTried(true) - before;
            r.step(k + "after its start is refused, half a second of alcProcessContext",
                   waiting() + ", " + (tried ? std::to_string(tried) + " starts tried" : "no start tried"));
            h.hold();
            alengine::RefuseStartsForTesting(false);
            r.step(k + "let through, with nobody asking",
                   runsWithinMs(4000) ? "the engine starts by itself" : "the engine stays stopped");
            break;
        }
        case Event::kConfigurationRefused: {
            // Refused, and a second of a guest's alcProcessContext, each 10 ms,
            // and its questions: a start tried on the guests' threads once in
            // half a second, not a hundred times. Then let go, with nobody
            // asking anything: the engine's own retry starts it -- a guest
            // whose looping music is never asked about is not left silent.
            const uint64_t before = startsTried(true);
            const Clock::time_point t = Clock::now();
            while (since(t) < 1000) {
                r.call("_alcProcessContext", {r.ctx});
                r.geti(stream, kSourceState);
                usleep(10000);
            }
            const uint64_t tried = startsTried(true) - before;
            r.step(k + "a second of alcProcessContext while starts are refused",
                   waiting() + ", " + (tried <= 3 ? "at most one start in half a second" : std::to_string(tried) + " starts"));
            h.hold();
            alengine::RefuseStartsForTesting(false);
            r.step(k + "let through, with nobody asking",
                   runsWithinMs(4000) ? "the engine starts by itself" : "the engine stays stopped");
            break;
        }
        case Event::kConfigurationTwice:
            r.step(k + "the engine stopped again after the first was handed back", waiting());
            fromAnotherThread([] { alengine::PostConfigurationChange(); });
            alengine::SystemEventsDrain();
            alengine::SetStartHoldForTesting(0);
            break;
        case Event::kBackground:
            alengine::Notify(alengine::SystemEvent::kEnteringForeground);
            alengine::SystemEventsDrain();
            if (!current) {
                r.call("_alcMakeContextCurrent", {r.ctx});
                h.go();
            }
            break;
        case Event::kUnannounced: {
            // Found by a question, the other thread's or this one's, and
            // started again by one once the hold for a notice has passed.
            const Clock::time_point u = Clock::now();
            while (!alengine::EngineRunning() && since(u) < 2000) {
                r.geti(stream, kSourceState);
                usleep(5000);
            }
            break;
        }
        default:
            break;
    }
    h.go();
    const Clock::time_point heard = Clock::now();
    // Measured from where each stands as it is heard again: what the engine
    // has to start again, and nothing that came before.
    const double loopAt = secOf(r, loop) * 1000.0, streamAt = secOf(r, stream) * 1000.0;

    // Afterwards: the stream polled until it drains, its processed count
    // written down each time it changes, and 0.2 s in, where each stands.
    std::string counts, after_loop, after_stream, running;
    uint32_t last = 0xFFFFFFFFu, most = 0;
    int jumps = 0;
    double drained = -1;
    bool asked = false;
    while (since(heard) < 2000) {
        const uint32_t p = r.geti(stream, kProcessed);
        if (p != last) {
            if (last != 0xFFFFFFFFu && (p < last || p > last + 1)) ++jumps;
            counts += (counts.empty() ? "" : " ") + std::to_string(p);
            last = p;
        }
        most = std::max(most, p);
        if (!asked && since(heard) >= 200) {
            asked = true;
            const double at = since(heard);
            const float ls = secOf(r, loop), ss = secOf(r, stream);
            after_loop = stateName(r.geti(loop, kSourceState)) + ", " + lapClock(ls, loopAt + at, 500.0);
            after_stream = stateName(r.geti(stream, kSourceState)) + ", " + clockOf(ss, streamAt + at);
            running = alengine::EngineRunning() ? "running" : "not running";
            printf("  numbers/%s0.2 s after: loop %.4f expected %.4f, stream %.4f expected %.4f\n", k.c_str(), ls,
                   std::fmod((loopAt + at) / 1000.0, 0.5), ss, (streamAt + at) / 1000.0);
        }
        if (r.geti(stream, kSourceState) != kPlaying) {
            drained = since(heard);
            break;
        }
        usleep(5000);
    }
    // The last buffer done is the stream stopped, at one moment: a count read
    // just before the state is the one before it.
    if (const uint32_t p = r.geti(stream, kProcessed); p != last) {
        if (p < last || p > last + 1) ++jumps;
        counts += (counts.empty() ? "" : " ") + std::to_string(p);
        last = p;
        most = std::max(most, p);
    }
    r.step(k + "the loop 0.2 s after it is heard again", after_loop);
    r.step(k + "the stream 0.2 s after it is heard again", after_stream);
    // From where it stood, one at a time, to all four.
    std::string expected;
    for (uint32_t p = processed0; p <= 4; ++p) expected += (expected.empty() ? "" : " ") + std::to_string(p);
    r.step(k + "the stream's processed count until it drains",
           counts == expected ? "one at a time from where it stood"
           : jumps            ? "jumps: " + counts
           : most == 4        ? "not from where it stood: " + counts
                              : "stops short: " + counts);
    const double left = 1000.0 - streamAt;
    r.step(k + "the stream drains as much later as it had left",
           std::string(drained < 0 ? "never" : drained < left - 100 ? "early" : drained <= left + 200 ? "on time" : "late") +
               ", " + r.state(stream));
    printf("  numbers/%sdrains: %.0f ms after, %.0f left; counts %s\n", k.c_str(), drained, left, counts.c_str());
    r.step(k + "the paused one", stateName(r.geti(paused, kSourceState)) +
                                    (secOf(r, paused) == paused0 ? " where it was" : " moved"));
    // Measured from a reading as the play returns, as the others are from
    // one as they are heard: not the call's own wait for the lock.
    r.call("_alSourcePlay", {paused});
    const Clock::time_point t = Clock::now();
    const double resumed = secOf(r, paused) * 1000.0;
    sleepMs(150);
    r.step(k + "...played again", clockOf3(r, paused, resumed + since(t)));
    double ended = -1;
    while (since(t) < 1500) {
        if (r.geti(paused, kSourceState) != kPlaying) {
            ended = since(t);
            break;
        }
        usleep(2000);
    }
    const double rest = 500.0 - resumed;
    r.step(k + "...and ends as much later as it had left",
           std::string(ended < 0 ? "never" : ended < rest - 100 ? "early" : ended <= rest + 200 ? "on time" : "late") +
               ", " + stateName(r.geti(paused, kSourceState)));
    r.step(k + "the played-out one",
           stateName(r.geti(played, kSourceState)) + (secOf(r, played) == 0.1f ? ", the whole sound" : ", not all of it"));
    r.step(k + "the engine 0.2 s after", running);
    h.forget();
    for (uint32_t s : {loop, stream, paused, played}) r.drop(s);
}

// Three edges, a 1.5 s sound playing in each. A seek made just before the app
// goes to the background, before the node has rendered from it -- the engine
// still renders, so its clock is read, and reads no later than the seek --
// stands at the seek's target, not where the source was before it. An
// interruption whose answer waits 0.3 s on the engine's queue (as it waits
// behind a guest's call that holds the lock, or across a suspension) stands
// where it was when the system told it: no further on than the time between a
// reading before the stop and the notice, however slow the stop, and not that
// and the wait. A beginning told before the guest took its session back, and
// answered after it, is over: the engine runs and the sound moves. And the app
// made active over another app's audio after a stop nothing announced starts
// nothing -- not that answer, not a guest's question after the hold -- until
// it is made active with none; nor does it after an end whose start was
// refused, when the engine's own retry of that end is queued: the retry is
// stale, and starts let through again, the engine stays stopped for 1.5 s.
inline void edges(Run& r, Hammer& h, const Kept& b) {
    const std::string k = "interrupt/where a source is taken off its node -- ";
    auto round = [&](int which) {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b.L});
        // A loop at a pitch of its own (on the engine, through a varispeed
        // made at the play): where it stands once the engine has stopped is
        // its clock's last reading carried on at its rate.
        if (which == 5 || which == 6) {
            r.call("_alSourcef", {s, kPitch, bitsOf(which == 5 ? 2.0f : 1.5f)});
            r.call("_alSourcei", {s, kLooping, 1});
        }
        r.call("_alSourcePlay", {s});
        sleepMs(150);
        h.hold();
        const Clock::time_point t0 = Clock::now();
        const float before = secOf(r, s);
        double told = 0, changed = 0;
        if (which == 5 || which == 6) {
            // Nothing asks it for 0.3 s (round 6: 0.3 s at 1.5 and then 2
            // for 0.25 s), so the last reading of its clock is that old when
            // the system stops the engine.
            if (which == 6) {
                sleepMs(300);
                changed = since(t0);
                r.call("_alSourcef", {s, kPitch, bitsOf(2.0f)});
                sleepMs(250);
            } else {
                sleepMs(300);
            }
            alengine::StopEngineAsTheSystemWould(true);
            told = since(t0);
            alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
        } else if (which == 0) {
            r.call("_alSourcef", {s, kSecOffset, bitsOf(1.0f)});
            alengine::Notify(alengine::SystemEvent::kEnteredBackground);
        } else if (which == 3) {
            alengine::StopEngineAsTheSystemWould(true);
            alengine::Notify(alengine::SystemEvent::kBecameActiveOverOtherAudio);
        } else if (which == 4) {
            alengine::RefuseStartsForTesting(true);
            alengine::StopEngineAsTheSystemWould(true);
            alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
            alengine::Notify(alengine::SystemEvent::kInterruptionEndedResume);
            alengine::Notify(alengine::SystemEvent::kBecameActiveOverOtherAudio);
        } else {
            alengine::DelaySystemQueueForTesting(300);
            alengine::StopEngineAsTheSystemWould(true);
            told = since(t0);
            alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
            if (which == 2) {
                sleepMs(50);
                alengine::SessionActivated();
            }
        }
        alengine::SystemEventsDrain();
        const float at = secOf(r, s);
        if (which == 0) {
            printf("  numbers/%sa seek: before %.4f, while it lasts %.4f\n", k.c_str(), before, at);
            r.step(k + "a seek just before the background, while it lasts",
                   stateName(r.geti(s, kSourceState)) + ", " +
                       (clockOf(at, 1000.0) == "with the clock" ? "where" : "not where") + " the seek put it");
            alengine::Notify(alengine::SystemEvent::kEnteringForeground);
        } else if (which == 1) {
            const double ms = at * 1000.0, from = before * 1000.0;
            printf("  numbers/%slate: before %.4f, told %.1f ms after, while it lasts %.4f\n", k.c_str(), before,
                   told, at);
            r.step(k + "an interruption answered 0.3 s late, while it lasts",
                   stateName(r.geti(s, kSourceState)) + ", " +
                       (ms >= from - kClockMs && ms <= from + told + kClockMs ? "where" : "not where") +
                       " it was when the system told it");
            alengine::Notify(alengine::SystemEvent::kInterruptionEndedResume);
        } else if (which == 2) {
            sleepMs(100);
            const float later = secOf(r, s);
            r.step(k + "a beginning told before the guest took its session back, answered after",
                   std::string(alengine::EngineRunning() ? "the engine running" : "the engine not running") +
                       ", the sound " + (later > at ? "moving" : "still"));
        } else if (which == 5 || which == 6) {
            // The sound's own time run: 2 for the whole time asked (round 6:
            // 1.5 up to the change and 2 after it), modulo the 1.5 s loop.
            const double ran = which == 5 ? 2.0 * told : 1.5 * changed + 2.0 * (told - changed);
            printf("  numbers/%sa loop at pitch %s: before %.4f, the stop told %.1f ms on, while it lasts %.4f, "
                   "expected %.4f\n",
                   k.c_str(), which == 5 ? "2" : "1.5 and then 2", before, told, at,
                   std::fmod(before + ran / 1000.0, 1.5));
            r.step(k + (which == 5 ? "a loop at pitch 2, last asked 0.3 s before the stop, while it lasts"
                                   : "a loop at pitch 1.5 and then 2, last asked 0.55 s before the stop, while it lasts"),
                   stateName(r.geti(s, kSourceState)) + ", " + lapClock(at, before * 1000.0 + ran, 1500.0));
            alengine::Notify(alengine::SystemEvent::kInterruptionEndedResume);
            alengine::SystemEventsDrain();
            if (which == 5) {
                // Heard again from there, at its rate: what it ran, over the
                // rate, against the clock (the node's start costs as much at
                // any rate).
                const float from = secOf(r, s);
                const Clock::time_point t1 = Clock::now();
                sleepMs(300);
                const float to = secOf(r, s);
                const double el = since(t1);
                const double moved = std::fmod(to - from + 1.5, 1.5) * 1000.0 / 2.0;
                r.step(k + "...0.3 s after it is heard again, what it ran over its rate",
                       std::fabs(moved - el) <= kClockMs ? "with the clock"
                       : moved < el                        ? "behind the clock"
                                                           : "ahead of the clock");
            }
        } else if (which == 4) {
            alengine::RefuseStartsForTesting(false);
            r.step(k + "an end whose start was refused, then made active over other audio, for 1.5 s",
                   runsWithinMs(1500) ? "the engine started" : "the engine stays stopped");
            alengine::Notify(alengine::SystemEvent::kBecameActive);
            alengine::SystemEventsDrain();
            r.step(k + "...then made active with none, after the refused end",
                   alengine::EngineRunning() ? "the engine running" : "the engine not running");
        } else {
            // Past the hold a question would start it after.
            sleepMs(700);
            secOf(r, s);
            r.step(k + "made active over other audio after a stop nothing announced, and asked 0.7 s on",
                   std::string(alengine::EngineRunning() ? "the engine running" : "the engine not running") +
                       ", the sound " + stateName(r.geti(s, kSourceState)));
            alengine::Notify(alengine::SystemEvent::kBecameActive);
            alengine::SystemEventsDrain();
            r.step(k + "...then made active with none",
                   alengine::EngineRunning() ? "the engine running" : "the engine not running");
        }
        alengine::SystemEventsDrain();
        h.go();
        r.drop(s);
    };
    round(0);
    round(1);
    round(2);
    round(3);
    round(4);
    round(5);
    round(6);
}

// A new session is a new launch, and a play while the session waits is heard
// when it can be -- two ways a source was left waiting for good. A guest's
// interruption ends without saying to resume, and the guest never takes its
// session back; the session ends and another opens a device and plays a
// stream: it is heard at once. And a guest that closes its device in its
// interruption listener, and opens one and plays a stream in its listener's
// end, which runs before the engine's answer to it: once that answer comes,
// the stream is heard. And an end without saying to resume that comes after
// the session it interrupted has gone, early in the next: that session does
// not await its guest, and its stream is heard at once. Each stream of four quarter-second buffers, as it is
// heard again: with the clock 0.2 s on, its processed count one at a time,
// and drained as much later as it had left.
inline void newSessions(Run& r, Hammer& h, Kept& b) {
    const std::string k = "interrupt/a session after an interruption -- ";
    auto open = [&] {
        r.dev = r.call("_alcOpenDevice", {0});
        r.ctx = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alListenerf", {kGain, bitsOf(0.0f)});
        b.M = r.buffer("M", kMono16, 0.5, 22050);
        b.H = r.buffer("H", kMono16, 0.25, 22050);
        b.L = r.buffer("L", kMono16, 1.5, 22050);
        b.S = r.buffer("S", kMono16, 0.1, 22050);
        r.quiet();
    };
    auto close = [&] {
        r.call("_alcMakeContextCurrent", {0});
        r.call("_alcDestroyContext", {r.ctx});
        r.call("_alcCloseDevice", {r.dev});
        r.quiet();
    };
    auto heard = [&](const std::string& what, uint32_t stream) {
        const Clock::time_point t = Clock::now();
        const double from = secOf(r, stream) * 1000.0;
        std::string counts, clock;
        uint32_t last = 0xFFFFFFFFu;
        double drained = -1;
        bool asked = false;
        while (since(t) < 2000) {
            const uint32_t p = r.geti(stream, kProcessed);
            if (p != last) counts += (counts.empty() ? "" : " ") + std::to_string(last = p);
            if (!asked && since(t) >= 200) {
                asked = true;
                clock = stateName(r.geti(stream, kSourceState)) + ", " + clockOf(secOf(r, stream), from + since(t));
            }
            if (r.geti(stream, kSourceState) != kPlaying) {
                drained = since(t);
                break;
            }
            usleep(5000);
        }
        if (const uint32_t p = r.geti(stream, kProcessed); p != last) counts += " " + std::to_string(p);
        const double left = 1000.0 - from;
        r.step(k + what + ", 0.2 s after it is heard", clock);
        r.step(k + what + ", until it drains",
               counts + "; " + (drained < 0 ? "never" : drained < left - 100 ? "early" : drained <= left + 200 ? "on time" : "late"));
        printf("  numbers/%s%s: from %.0f ms, drained %.0f ms after for %.0f left, counts %s\n", k.c_str(), what.c_str(),
               from, drained, left, counts.c_str());
    };
    h.forget();
    // The first: the end does not say to resume, and the session ends.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        alengine::StopEngineAsTheSystemWould(true);
        alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
        alengine::Notify(alengine::SystemEvent::kInterruptionEnded);
        alengine::SystemEventsDrain();
        r.drop(s);
        close();
        alengine::Reset();
        open();
        const uint32_t stream = r.genSource();
        r.queue(stream, {b.H, b.H, b.H, b.H});
        r.call("_alSourcePlay", {stream});
        heard("another guest's stream, played after it", stream);
        r.drop(stream);
    }
    // The second: the device closed in the listener, opened and played in its
    // end, the engine's answer to the end after that.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        alengine::StopEngineAsTheSystemWould(true);
        alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
        alengine::SystemEventsDrain();
        r.drop(s);
        close();
        open();
        const uint32_t stream = r.genSource();
        r.queue(stream, {b.H, b.H, b.H, b.H});
        r.call("_alSourcePlay", {stream});
        r.step(k + "a stream played in the guest's end, before the engine's",
               stateName(r.geti(stream, kSourceState)) + (alengine::EngineRunning() ? ", the engine running" : ", waiting"));
        alengine::Notify(alengine::SystemEvent::kInterruptionEndedResume);
        alengine::SystemEventsDrain();
        heard("that stream, once the end is answered", stream);
        r.drop(stream);
    }
    // The third: the beginning answered in one session, the end not saying to
    // resume in the next, before it plays.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        alengine::StopEngineAsTheSystemWould(true);
        alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
        alengine::SystemEventsDrain();
        r.drop(s);
        close();
        alengine::Reset();
        open();
        alengine::Notify(alengine::SystemEvent::kInterruptionEnded);
        alengine::SystemEventsDrain();
        const uint32_t stream = r.genSource();
        r.queue(stream, {b.H, b.H, b.H, b.H});
        r.call("_alSourcePlay", {stream});
        heard("a stream after an end told in the next session", stream);
        r.drop(stream);
    }
}

// Interruptions, or new engines, one after another, with a loop and a stream
// playing -- the stream kept fed, as a guest keeps it -- and the footprint
// after each.
inline void rounds(Run& r, Hammer& h, const Kept& b, bool reset, int n) {
    const uint32_t loop = r.genSource(), stream = r.genSource();
    r.call("_alSourcei", {loop, kBuffer, b.M});
    r.call("_alSourcei", {loop, kLooping, 1});
    r.queue(stream, {b.H, b.H, b.H, b.H});
    r.call("_alSourcePlay", {loop});
    r.call("_alSourcePlay", {stream});
    h.watch({loop, stream});
    std::vector<double> after;
    int stopped = 0;
    for (int i = 0; i < n; ++i) {
        void* pool = objc_autoreleasePoolPush();
        if (reset) {
            alengine::Notify(alengine::SystemEvent::kMediaServicesReset);
            alengine::SystemEventsDrain();
        } else {
            alengine::StopEngineAsTheSystemWould(i % 2 == 0);
            alengine::Notify(alengine::SystemEvent::kInterruptionBegan);
            alengine::SystemEventsDrain();
            alengine::Notify(alengine::SystemEvent::kInterruptionEndedResume);
            alengine::SystemEventsDrain();
        }
        sleepMs(60);
        // Fed: what it has played taken back and queued again.
        const uint32_t p = r.geti(stream, kProcessed);
        if (p) {
            r.call("_alSourceUnqueueBuffers", {stream, p, kOut});
            for (uint32_t j = 0; j < p; ++j) r.queue(stream, {b.H});
        }
        if (r.geti(stream, kSourceState) != kPlaying || r.geti(loop, kSourceState) != kPlaying) ++stopped;
        objc_autoreleasePoolPop(pool);
        after.push_back(footprintMB());
    }
    const size_t held = alengine::HandoverHeld();
    h.forget();
    r.drop(loop);
    r.drop(stream);
    sleepMs(50);
    printf("  %s: after each", reset ? "new engines" : "interruptions");
    for (double m : after) printf(" %.2f", m);
    // From the fourth: the first few pay for what is made once.
    const size_t from = std::min<size_t>(3, after.size() - 1);
    printf("; growth per round after the third %.4f MB; stopped %d; held while playing %zu; held once gone %zu\n",
           (after.back() - after[from]) / std::max<size_t>(1, after.size() - 1 - from), stopped, held,
           alengine::HandoverHeld());
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, int n) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter cpu(img, memory, loader);
    printf("\n== OpenAL on the engine: what the system does to audio\n");
    fflush(stdout);
    void* pool = objc_autoreleasePoolPush();
    uint64_t calls = 0;
    {
        Hammer h;
        Run r(cpu, memory, true);
        r.dev = r.call("_alcOpenDevice", {0});
        r.ctx = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alListenerf", {kGain, bitsOf(0.0f)});
        Kept b;
        b.M = r.buffer("M", kMono16, 0.5, 22050);
        b.H = r.buffer("H", kMono16, 0.25, 22050);
        b.L = r.buffer("L", kMono16, 1.5, 22050);
        b.S = r.buffer("S", kMono16, 0.1, 22050);
        r.quiet();
        const std::pair<Event, Guest> kScenarios[] = {
            {Event::kInterruptionStopped, Guest::kNothing},
            {Event::kInterruptionStopped, Guest::kNoContext},
            {Event::kInterruptionStopped, Guest::kNoContextSuspended},
            {Event::kInterruptionStopped, Guest::kProcessOnly},
            {Event::kInterruptionPaused, Guest::kNothing},
            {Event::kInterruptionPaused, Guest::kNoContext},
            {Event::kInterruptionNoticedFirst, Guest::kNothing},
            {Event::kInterruptionNotResumed, Guest::kNothing},
            {Event::kInterruptionOverOtherAudio, Guest::kNothing},
            {Event::kInterruptionRefused, Guest::kNothing},
            {Event::kConfiguration, Guest::kNothing},
            {Event::kConfigurationNoticedFirst, Guest::kNothing},
            {Event::kConfigurationNewFormat, Guest::kNothing},
            {Event::kConfigurationRefused, Guest::kNothing},
            {Event::kConfigurationTwice, Guest::kNothing},
            {Event::kReset, Guest::kNothing},
            {Event::kBackground, Guest::kNothing},
            {Event::kBackground, Guest::kNoContext},
            {Event::kUnannounced, Guest::kNothing},
        };
        for (const auto& [ev, g] : kScenarios) {
            void* inner = objc_autoreleasePoolPush();
            scenario(r, h, b, ev, g);
            objc_autoreleasePoolPop(inner);
        }
        edges(r, h, b);
        newSessions(r, h, b);
        for (const Step& s : r.steps) printf("  %s: %s\n", s.label.c_str(), s.value.c_str());
        fflush(stdout);
        r.steps.clear();
        if (n > 0) {
            printf("\n== the footprint over %d rounds\n", n);
            rounds(r, h, b, false, n);
            rounds(r, h, b, true, n);
        }
        calls = h.calls();
        if (!r.declined_.empty()) printf("  declined:%s\n", r.declined_.c_str());
    }
    objc_autoreleasePoolPop(pool);
    printf("  the other thread's calls: %llu\n", (unsigned long long)calls);
    uint64_t answered = 0, elsewhere = 0;
    alengine::SystemAnswers(&answered, &elsewhere);
    printf("  the system's answers: %llu, off the engine's queue %llu\n", (unsigned long long)answered,
           (unsigned long long)elsewhere);
    printf("  survived\n");
    fflush(stdout);
    return 0;
}

}  // namespace alinterrupt
