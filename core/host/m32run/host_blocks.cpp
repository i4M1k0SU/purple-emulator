// Part of core/host/m32run.cpp: --end's count of the blocks the process allocated since it began to count, whoever asked for them, that are still there.
//
// The allocator's own statistics do not say: on macOS 27 they count what it
// keeps of freed blocks for the next ones too, which is thousands, and grows
// with the run whether or not anything is left behind. So each block is noted
// as it is made and struck out as it is freed, by the hook in the allocator
// that the system's own leak tools listen on.

// (what happened, the zone, a block or a size, a size, the block made, ...).
// The C library exports it and its headers do not declare it.
extern "C" void (*malloc_logger)(uint32_t type, uintptr_t zone, uintptr_t first, uintptr_t second, uintptr_t made,
                                 uint32_t skipped);

namespace {

class HostBlocks {
public:
    static void watch() {
        void* room = mmap(nullptr, kRoom * sizeof(Block), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (room == MAP_FAILED) return;
        blocks_ = static_cast<Block*>(room);
        malloc_logger = heard;
    }
    // None at all if there was no room for them, which no check takes for an answer.
    static ptrdiff_t left() { return full_ || !blocks_ ? -1 : static_cast<ptrdiff_t>(count_); }
    static void stop() { malloc_logger = nullptr; }
    // The sizes there are most of, "how many of how many bytes" each.
    static std::string sizes(size_t most) {
        std::map<size_t, size_t> of;
        for (size_t i = 0; blocks_ && i < kRoom; ++i)
            if (blocks_[i].at) ++of[blocks_[i].size];
        std::vector<std::pair<size_t, size_t>> order;
        for (auto& [size, n] : of) order.emplace_back(n, size);
        std::sort(order.rbegin(), order.rend());
        std::string text;
        for (size_t i = 0; i < order.size() && i < most; ++i)
            text += (i ? ", " : "") + std::to_string(order[i].first) + " of " + std::to_string(order[i].second);
        return text;
    }

private:
    struct Block {
        uintptr_t at;
        size_t size;
    };
    static constexpr size_t kRoom = size_t{1} << 23;
    static constexpr uint32_t kMade = 2, kFreed = 4, kOfZone = 8;

    static size_t placeOf(uintptr_t at) { return (at >> 4) * 0x9e3779b97f4a7c15ull >> 41; }
    static void note(uintptr_t at, size_t size) {
        if (count_ > kRoom / 2) full_ = true;
        if (!at || full_) return;
        size_t i = placeOf(at);
        while (blocks_[i].at && blocks_[i].at != at) i = (i + 1) % kRoom;
        count_ += !blocks_[i].at;
        blocks_[i] = {at, size};
    }
    static void strike(uintptr_t at) {
        size_t i = placeOf(at);
        while (blocks_[i].at && blocks_[i].at != at) i = (i + 1) % kRoom;
        if (!at || !blocks_[i].at) return;  // made before the count began
        --count_;
        // Those after it that it stood in the way of move up.
        for (size_t next = (i + 1) % kRoom; blocks_[next].at; next = (next + 1) % kRoom) {
            const size_t from_home = (next - placeOf(blocks_[next].at)) % kRoom;
            if (from_home < (next - i) % kRoom) continue;
            blocks_[i] = blocks_[next];
            i = next;
        }
        blocks_[i] = {};
    }
    // It is called by whichever thread allocates, and may allocate nothing.
    static void heard(uint32_t type, uintptr_t, uintptr_t first, uintptr_t second, uintptr_t made, uint32_t) {
        if (!(type & kOfZone)) return;  // pages, which are no blocks
        os_unfair_lock_lock(&lock_);
        if (type & kFreed) strike(first);
        if (type & kMade) note(made, type & kFreed ? second : first);
        os_unfair_lock_unlock(&lock_);
    }

    static inline os_unfair_lock lock_ = OS_UNFAIR_LOCK_INIT;
    static inline Block* blocks_ = nullptr;
    static inline size_t count_ = 0;
    static inline bool full_ = false;
};

}  // namespace
