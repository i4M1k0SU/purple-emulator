#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>

namespace ios32 {

// When the main thread stops for something, as a thread that is to begin behind it
// asks; see ObjCBridge::startBehindMain. Nothing of the bridge's is held while one waits
// here, and the main thread pays an increment for each of its own waits while none does.
class MainRests {
public:
    // The main thread's run loop is about to sleep, or has woken.
    void sleeps(bool on) {
        asleep_.store(on, std::memory_order_seq_cst);
        if (on) rests();
    }

    // The main thread stands in a wait of the guest's, said each time round it.
    void rests() {
        rests_.fetch_add(1, std::memory_order_seq_cst);
        if (!waiting_.load(std::memory_order_seq_cst)) return;
        { std::lock_guard<std::mutex> held(mutex_); }
        wake_.notify_all();
    }

    // Waits until the main thread has stopped, for `seconds` at the most, or until
    // `ending` says there is nothing to wait for any more. Whether it stopped. Once that
    // time has been waited out nobody waits until the main thread has stopped again, nor
    // for kTired after: a main thread that has worked for so long is tired, and one that
    // starts a thread for each file it reads would be held up at every one.
    template <typename Ending>
    bool await(double seconds, const Ending& ending) {
        using Clock = std::chrono::steady_clock;
        const auto until = Clock::now() + std::chrono::duration<double>(seconds);
        waiting_.fetch_add(1, std::memory_order_seq_cst);
        const uint64_t before = rests_.load(std::memory_order_seq_cst);
        const bool tired = tired_since_.load(std::memory_order_relaxed) == before ||
                           Clock::now() < tired_until_.load(std::memory_order_relaxed);
        const auto rested = [&] {
            return asleep_.load(std::memory_order_seq_cst) || rests_.load(std::memory_order_seq_cst) != before;
        };
        bool stopped = false;
        {
            std::unique_lock<std::mutex> held(mutex_);
            while (!(stopped = rested()) && !tired && !ending()) {
                if (Clock::now() >= until) {
                    tired_since_.store(before, std::memory_order_relaxed);
                    tired_until_.store(Clock::now() + kTired, std::memory_order_relaxed);
                    break;
                }
                wake_.wait_for(held, std::chrono::milliseconds(2));
            }
        }
        waiting_.fetch_sub(1, std::memory_order_seq_cst);
        return stopped;
    }

    static constexpr std::chrono::seconds kTired{1};

private:
    std::atomic<bool> asleep_{false};
    std::atomic<uint32_t> waiting_{0};
    std::atomic<uint64_t> rests_{0};
    // What rests_ was as a wait ran out, and no count at first.
    std::atomic<uint64_t> tired_since_{UINT64_MAX};
    std::atomic<std::chrono::steady_clock::time_point> tired_until_{std::chrono::steady_clock::time_point::min()};
    std::mutex mutex_;
    std::condition_variable wake_;
};

}  // namespace ios32
