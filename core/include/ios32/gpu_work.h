// Which of the command buffers this process has begun the GPU has finished
// with: what a GL fence is a question about, and an occlusion query's answer
// waits for.
//
// A fence is signalled when everything issued before it has run. What was
// issued before it is in the command buffers begun before it, the open one
// included, so a fence is a number: that of the last buffer begun when it was
// made. It is signalled when no buffer up to that number is still unfinished --
// each of them and not the last alone, because nothing Metal says promises that
// a queue's buffers complete in the order they were committed.
//
// A buffer is counted from where it is begun rather than from its commit, so
// that a fence made in the middle of a frame has something to wait for before
// the frame is handed over. The renderer gives each buffer one of the Buffers
// below, held by its completed handler (beganWork in
// src/metal_gl/state_census.mm): the handler says it has finished, and a buffer
// let go without a commit, whose handler is never called, says so when the
// handler goes with it. Neither can be missed, so a wait always ends.
//
// A lock of its own, and never held while anything is waited for but the
// condition: a completed handler runs on one of Metal's threads and a waiting
// guest holds neither the renderer nor the bridge.
#pragma once

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <set>

namespace ios32 {

class GpuWork {
public:
    class Buffer {
    public:
        explicit Buffer(GpuWork& work) : work_(work), number_(work.begin()) {}
        ~Buffer() { finished(); }
        Buffer(const Buffer&) = delete;
        Buffer& operator=(const Buffer&) = delete;
        uint64_t number() const { return number_; }
        // Said once or twice, by the handler and by the end of it.
        void finished() const { work_.finish(number_); }

    private:
        GpuWork& work_;
        const uint64_t number_;
    };

    // The number of the last buffer begun, 0 before the first.
    uint64_t last() const {
        std::lock_guard<std::mutex> lk(mutex_);
        return last_;
    }

    // Whether every buffer up to `number` has finished.
    bool done(uint64_t number) const {
        std::lock_guard<std::mutex> lk(mutex_);
        return doneLocked(number);
    }

    // Waits until it has, for `nanoseconds` at the most, and says whether it
    // did. A time too long for the clock to add up is no limit at all, which is
    // what GL_TIMEOUT_IGNORED is.
    bool wait(uint64_t number, uint64_t nanoseconds) const {
        std::unique_lock<std::mutex> lk(mutex_);
        const auto done = [&] { return doneLocked(number); };
        if (nanoseconds > kLongestWait) {
            finished_.wait(lk, done);
            return true;
        }
        return finished_.wait_for(lk, std::chrono::nanoseconds(nanoseconds), done);
    }

private:
    // Ten years.
    static constexpr uint64_t kLongestWait = 10ull * 365 * 24 * 3600 * 1000000000ull;

    uint64_t begin() {
        std::lock_guard<std::mutex> lk(mutex_);
        unfinished_.insert(++last_);
        return last_;
    }

    void finish(uint64_t number) {
        {
            std::lock_guard<std::mutex> lk(mutex_);
            if (!unfinished_.erase(number)) return;
        }
        finished_.notify_all();
    }

    bool doneLocked(uint64_t number) const {
        return unfinished_.empty() || *unfinished_.begin() > number;
    }

    mutable std::mutex mutex_;
    mutable std::condition_variable finished_;
    uint64_t last_ = 0;
    std::set<uint64_t> unfinished_;
};

}  // namespace ios32
