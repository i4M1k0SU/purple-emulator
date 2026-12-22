// How long the GPU spent on what the Metal renderer committed, for the
// launcher's system information readout (ios32/SystemInfo.swift).
//
// Metal says of each command buffer when the GPU began executing it and when
// it finished (GPUStartTime and GPUEndTime, seconds on the host's clock), and
// says it in the buffer's completion handler. The renderer hands every one of
// those intervals to note(), and the readout takes the sum twice a second and
// divides by the wall time that went by: the share of the window in which the
// GPU was busy with a command buffer of ours. Nothing else in the process
// commits one, and what the system's compositor spends is not this process's
// to read -- the counters that say so are IOKit's, which an app does not ask.
//
// Overlapping intervals are counted once. A queue's buffers are executed in
// the order they were committed but not one at a time: the GPU may begin the
// next while the last is finishing, and two buffers in flight for the same
// millisecond are a millisecond of a busy GPU, not two. So what is kept is
// how far the time already counted reaches, and an interval adds only the
// part of itself that is later than that. The handlers of one queue arrive in
// the order of the commits, which is the order of the starts, and for
// intervals in that order this is their union exactly. One that arrives out
// of order, behind time already counted, adds nothing: the sum may fall short
// of the union and never passes it.
//
// Nothing is measured unless the readout is on the screen. wanted() is one
// relaxed load, and it is the whole of what a commit pays when it is off: the
// renderer asks it before it gives a buffer a completion handler at all (see
// noteGpuTimeOf in src/metal_gl/state_census.mm). When it is on a completed
// buffer costs that handler -- a block copied at the commit and called on one
// of Metal's threads -- and in it two reads of the buffer's properties and a
// lock nobody else is holding around three additions.
//
// A header and nothing else, so that tools/gpu_time_check.cpp holds the rule
// with no renderer: m32run has no Metal device and links none of this.
#pragma once

#include <atomic>
#include <os/lock.h>

namespace ios32 {

class GpuTime {
public:
    bool wanted() const { return wanted_.load(std::memory_order_relaxed); }

    // Turned on, the sum starts from nothing: what completed while nobody was
    // asking was not noted, and the first window is a whole one.
    void setWanted(bool on) {
        os_unfair_lock_lock(&lock_);
        busy_ = 0;
        os_unfair_lock_unlock(&lock_);
        wanted_.store(on, std::memory_order_relaxed);
    }

    // One completed command buffer's interval on the GPU. A buffer that was
    // never executed -- one that failed, or was committed with nothing in it
    // on a system that says nought for that -- has no interval, and one whose
    // end is not after its start has none either.
    void note(double start, double end) {
        if (!wanted()) return;
        if (!(start > 0) || !(end > start)) return;
        os_unfair_lock_lock(&lock_);
        if (start < covered_) start = covered_;
        if (end > start) {
            busy_ += end - start;
            covered_ = end;
        }
        os_unfair_lock_unlock(&lock_);
    }

    // The seconds noted since the last take, which the asker divides by its
    // own window.
    double take() {
        os_unfair_lock_lock(&lock_);
        const double busy = busy_;
        busy_ = 0;
        os_unfair_lock_unlock(&lock_);
        return busy;
    }

private:
    std::atomic<bool> wanted_{false};
    os_unfair_lock lock_ = OS_UNFAIR_LOCK_INIT;
    // Seconds of a busy GPU since the last take, and the time up to which
    // they have been counted.
    double busy_ = 0;
    double covered_ = 0;
};

// The process's one: the renderer notes into it and the launcher takes from
// it. A variable and not a function with a static in it, which would put a
// second load -- the guard's -- in front of the one a commit pays.
inline GpuTime g_gpu_time;

}  // namespace ios32
