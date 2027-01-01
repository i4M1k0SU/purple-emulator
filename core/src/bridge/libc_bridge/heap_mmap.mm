// Part of core/src/bridge/libc_bridge.mm: the guest heap and mmap.
// ------------------------------------------------------------- guest heap

thread_local uint32_t GuestHeap::watch_lr = 0;
thread_local uint32_t GuestHeap::watch_up[2] = {0, 0};

// See LibcBridge::takeYield.
thread_local bool LibcBridge::yield_ = false;

// The unwinder record a device keeps in thread-local storage: the SjLj chain
// head and __cxa_eh_globals. See the declarations for why it is per thread and
// why it carries a session number.
thread_local uint32_t LibcBridge::sjlj_top_ = 0;
thread_local std::vector<uint32_t> LibcBridge::caught_exceptions_;
thread_local std::vector<uint32_t> LibcBridge::objc_exceptions_;
thread_local uint32_t LibcBridge::pending_exc_ = 0;
thread_local uint32_t LibcBridge::pending_handler_ = 0;
thread_local uint64_t LibcBridge::unwind_session_ = 0;
std::atomic<uint64_t> LibcBridge::sessions_{0};

namespace {
// The file systems a phone of this era mounts, as getfsstat and statfs name
// them to an app: the read-only system volume at the root, devfs, and the data
// volume the app's own container is on. The numbers -- sizes and free space --
// are the host's for the same question; the names are the phone's, because
// the host's are the Mac's disks and the simulator's runtime volume.
//
// The data volume's flags, I/O size and subtype are an iPhone 5's on iOS
// 9.0.2 for the app's temporary directory (tools/devprobe/cases/
// os_directories.m, os.dir.statfs:tmp): nodev and no nosuid, two megabytes,
// and subtype 3, journaled HFSX. What the other two say is not measured,
// and an I/O size of nought there is the host's.
struct DeviceMount {
    const char* on;
    const char* from;
    const char* type;
    uint32_t type_number;
    uint32_t flags;
    uint32_t iosize;
    uint32_t fssubtype;
};
constexpr DeviceMount kDeviceMounts[] = {
    {"/", "/dev/disk0s1s1", "hfs", 17,
     MNT_RDONLY | MNT_LOCAL | MNT_ROOTFS | MNT_DOVOLFS | MNT_JOURNALED, 0, 0},
    {"/dev", "devfs", "devfs", 19, MNT_DONTBROWSE, 0, 0},
    {"/private/var", "/dev/disk0s1s2", "hfs", 17,
     MNT_NODEV | MNT_LOCAL | MNT_DOVOLFS | MNT_JOURNALED, 2u << 20, 3},
};
constexpr uint32_t kDeviceRootMount = 0, kDeviceDataMount = 2;
// struct statfs in the guest: the 64-bit-inode layout, which is the only one
// iOS has, and every field a fixed width -- so the host's offsets are the
// guest's.
constexpr uint32_t kGuestStatfsSize = 2168;
static_assert(sizeof(struct ::statfs) == kGuestStatfsSize, "statfs is the guest's layout");

void writeDeviceStatfs(GuestMemory& memory, uint32_t out, const DeviceMount& m,
                       const struct ::statfs& numbers) {
    struct ::statfs s {};
    s.f_bsize = numbers.f_bsize ? numbers.f_bsize : 512;
    s.f_iosize = m.iosize ? static_cast<int32_t>(m.iosize) : numbers.f_iosize;
    s.f_fssubtype = m.fssubtype;
    s.f_blocks = numbers.f_blocks;
    s.f_bfree = numbers.f_bfree;
    s.f_bavail = numbers.f_bavail;
    s.f_files = numbers.f_files;
    s.f_ffree = numbers.f_ffree;
    s.f_fsid.val[0] = static_cast<int32_t>(0x01000000u + static_cast<uint32_t>(&m - kDeviceMounts));
    s.f_fsid.val[1] = static_cast<int32_t>(m.type_number);
    s.f_owner = 0;
    s.f_type = m.type_number;
    s.f_flags = m.flags;
    snprintf(s.f_fstypename, sizeof s.f_fstypename, "%s", m.type);
    snprintf(s.f_mntonname, sizeof s.f_mntonname, "%s", m.on);
    snprintf(s.f_mntfromname, sizeof s.f_mntfromname, "%s", m.from);
    memory.writeBytes(out, &s, kGuestStatfsSize);
}

// ---- the device's volume: the names HFS+ kept, in the order HFSX kept them
//
// 32-bit iOS kept an app's files on HFSX, the case-sensitive HFS+, and every
// listing came out of its catalog: a B-tree keyed by the name's UTF-16 code
// units, each name stored decomposed. So readdir answered "." and "..", then
// every name in the order of its code units, capitals before small letters
// and "10" before "9", and a name made composed -- é as one character --
// came back decomposed (an iPhone 5 on iOS 9.0.2, tools/devprobe/cases/
// os_directories.m, os.dir.readdir and os.dir.name:composed,decomposed).
// The host's volume lists in an order of its own and keeps a name as it was
// made; looking a name up finds it in either form on both. What is not made
// here: two names that differ in case alone are one file on a host volume
// that does not tell them apart (a Mac's, unlike a phone's), and its listing
// has the one.
//
// A name as HFS+ kept it: decomposed as CFStringGetFileSystemRepresentation
// decomposes, which is HFS+'s own table -- some ranges stay composed. A name
// that is not UTF-8 is left as it is.
std::string hfsName(const char* name, size_t len) {
    size_t i = 0;
    while (i < len && !(static_cast<unsigned char>(name[i]) & 0x80)) ++i;
    if (i == len) return std::string(name, len);
    CFStringRef s = CFStringCreateWithBytes(nullptr, reinterpret_cast<const UInt8*>(name),
                                            static_cast<CFIndex>(len), kCFStringEncodingUTF8, false);
    if (!s) return std::string(name, len);
    std::vector<char> out(len * 4 + 16);
    const bool ok = CFStringGetFileSystemRepresentation(s, out.data(), static_cast<CFIndex>(out.size()));
    CFRelease(s);
    return ok ? std::string(out.data()) : std::string(name, len);
}

// The key HFSX's catalog ordered a name by: its UTF-16 code units. A byte
// that begins no UTF-8 sequence is a unit of its own value.
std::u16string hfsKey(const std::string& utf8) {
    std::u16string key;
    key.reserve(utf8.size());
    for (size_t i = 0; i < utf8.size();) {
        const unsigned char c = static_cast<unsigned char>(utf8[i]);
        uint32_t cp = c;
        size_t n = 1;
        if (c >= 0xF0) n = 4, cp = c & 0x07;
        else if (c >= 0xE0) n = 3, cp = c & 0x0F;
        else if (c >= 0xC0) n = 2, cp = c & 0x1F;
        if (n > 1) {
            bool whole = i + n <= utf8.size();
            for (size_t k = 1; whole && k < n; ++k) {
                const unsigned char t = static_cast<unsigned char>(utf8[i + k]);
                if ((t & 0xC0) != 0x80) whole = false;
                else cp = (cp << 6) | (t & 0x3F);
            }
            if (!whole) n = 1, cp = c;
        }
        if (cp >= 0x10000) {
            cp -= 0x10000;
            key.push_back(static_cast<char16_t>(0xD800 + (cp >> 10)));
            key.push_back(static_cast<char16_t>(0xDC00 + (cp & 0x3FF)));
        } else {
            key.push_back(static_cast<char16_t>(cp));
        }
        i += n;
    }
    return key;
}

using HfsEntry = HfsDirEntry;

// What is left of a host directory stream, read to its end and listed as
// the device's volume listed it: "." and ".." first, as HFS made them up,
// then every other name decomposed and in its catalog's order.
std::vector<HfsEntry> hfsListing(DIR* d) {
    std::vector<HfsEntry> dots, names;
    while (const struct dirent* e = ::readdir(d)) {
        HfsEntry h;
        h.ino = e->d_ino;
        h.seekoff = static_cast<uint64_t>(e->d_seekoff);
        h.type = e->d_type;
        const size_t n = strnlen(e->d_name, sizeof e->d_name);
        if ((n == 1 || n == 2) && e->d_name[0] == '.' && (n == 1 || e->d_name[1] == '.')) {
            h.name.assign(e->d_name, n);
            dots.push_back(std::move(h));
            continue;
        }
        h.name = hfsName(e->d_name, n);
        h.key = hfsKey(h.name);
        names.push_back(std::move(h));
    }
    std::sort(dots.begin(), dots.end(),
              [](const HfsEntry& x, const HfsEntry& y) { return x.name.size() < y.name.size(); });
    std::stable_sort(names.begin(), names.end(),
                     [](const HfsEntry& x, const HfsEntry& y) { return x.key < y.key; });
    for (HfsEntry& h : names) dots.push_back(std::move(h));
    return dots;
}

// d_reclen as HFS wrote it into the 64-bit-inode dirent: the two it made up
// are a struct hfs_extdotentry, 24 bytes, and every other is the kernel's
// EXT_DIRENT_LEN -- sizeof(struct direntry), 1048, less the 1023 of its
// name not used, rounded up to eight: 32 for a name of up to seven bytes
// (os.dir.readdir: 24 for "." and "..", 32 for "a" and ".hidden").
uint16_t hfsReclen(const std::string& name) {
    if (name == "." || name == "..") return 24;
    return static_cast<uint16_t>((name.size() + 32) & ~size_t{7});
}

// What pathconf says of a file on the device's volume where HFS+ answered
// otherwise than the host's volume does: a file's size in 64 bits and an
// extended attribute's in 31 (os.dir.pathconf:tmp, where the host's said 56
// and 56). The rest is the host's -- whether names differ in case among them,
// which is what the host's volume does.
long hfsPathconf(int name, long host) {
    if (host < 0) return host;
    if (name == _PC_FILESIZEBITS) return 64;
    if (name == _PC_XATTR_SIZE_BITS) return 31;
    return host;
}

// The comparison the host's fts is given, for the order above: an entry's
// name decomposed and compared by its code units.
int hfsFtsCompare(const FTSENT** x, const FTSENT** y) {
    const std::u16string a = hfsKey(hfsName((*x)->fts_name, (*x)->fts_namelen));
    const std::u16string b = hfsKey(hfsName((*y)->fts_name, (*y)->fts_namelen));
    return a < b ? -1 : b < a ? 1 : 0;
}

// A directory stream the host's glob reads through (GLOB_ALTDIRFUNC), over
// the listing above: glob sorts what it matched itself, and with GLOB_NOSORT
// it keeps the order the stream gave it, which on the device was the
// catalog's.
struct HfsGlobStream {
    std::vector<HfsEntry> entries;
    size_t next = 0;
    struct dirent cell;
};
void* hfsGlobOpen(const char* path) {
    DIR* d = ::opendir(path);
    if (!d) return nullptr;
    auto* s = new HfsGlobStream;
    s->entries = hfsListing(d);
    ::closedir(d);
    return s;
}
struct dirent* hfsGlobRead(void* stream) {
    auto* s = static_cast<HfsGlobStream*>(stream);
    if (s->next >= s->entries.size()) return nullptr;
    const HfsEntry& e = s->entries[s->next++];
    memset(&s->cell, 0, sizeof s->cell);
    const size_t n = std::min(e.name.size(), sizeof s->cell.d_name - 1);
    s->cell.d_ino = e.ino;
    s->cell.d_seekoff = e.seekoff;
    s->cell.d_reclen = hfsReclen(e.name);
    s->cell.d_namlen = static_cast<uint16_t>(n);
    s->cell.d_type = e.type;
    memcpy(s->cell.d_name, e.name.data(), n);
    return &s->cell;
}
void hfsGlobClose(void* stream) { delete static_cast<HfsGlobStream*>(stream); }
int hfsGlobLstat(const char* path, struct stat* st) { return ::lstat(path, st); }
int hfsGlobStat(const char* path, struct stat* st) { return ::stat(path, st); }

// A function-local static with an initialiser, rather than a `parsed` flag and
// two assignments: the language guarantees exactly one thread runs the
// initialiser and the rest wait, and this is now read from threads that hold
// nothing in common.
struct HeapWatchRange { uint32_t lo, hi; };
const HeapWatchRange& heapWatchRange() {
    static const HeapWatchRange r = [] {
        HeapWatchRange v{0, 0};
        if (const char* w = getenv("IOS32_HEAPWATCH")) {
            unsigned a = 0, b = 0;
            if (sscanf(w, "%x:%x", &a, &b) == 2) { v.lo = a; v.hi = b; }
        }
        return v;
    }();
    return r;
}
}  // namespace

// Whether the caller of every malloc and free is worth recording. Either
// diagnostic wants it: IOS32_HEAPWATCH prints it as the calls go by,
// IOS32_FREESITE keeps it so a fault report can name who freed what it
// faulted on. Immutable, read on the way into every allocation, and false in
// a run that asked for neither -- which is every run but the ones looking.
static bool freeSiteOn() {
    static const bool on = getenv("IOS32_FREESITE") != nullptr;
    return on;
}

bool GuestHeap::watching() { return heapWatchRange().hi != 0 || freeSiteOn(); }

// Whether a large block is zeroed as it goes back on the free list. See
// GuestHeap::release.
static bool largeFreedZeroOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_LARGE_FREED_ZERO");
        return !(v && v[0] == '0' && !v[1]);
    }();
    return on;
}

// See the declaration, and kLowMallocBase for what the low part is.
bool lowMallocArena() {
    static const bool on = [] {
        const char* v = getenv("IOS32_LOW_MALLOC");
        return !(v && v[0] == '0' && !v[1]);
    }();
    return on;
}

void GuestHeap::watchBlock(const char* what, uint32_t block, uint32_t size) const {
    const uint32_t lo = heapWatchRange().lo, hi = heapWatchRange().hi;
    if (!hi || !block) return;
    if (block + size <= lo || block >= hi) return;
    fprintf(stderr, "ios32: heap %-8s block %#x + %u (to %#x) lr %#x\n",
            what, block, size, block + size, watch_lr);
}

uint32_t GuestHeap::alloc(uint32_t size) {
    auto held = take();
    return allocLocked(size);
}

void GuestHeap::free(uint32_t addr) {
    auto held = take();
    freeLocked(addr);
}

// IOS32_MALLOC_LEFT=1: a tiny block nobody has had yet does not read as zeros
// to the guest that asked for it, but as a run of freed sixteen-byte blocks: two
// links of the free list, which iOS 9's malloc wrote as 0x30000000 for none, and
// the sizes at either end. That is what an app's first blocks held on a device,
// the system's own frameworks having used and freed blocks of every tiny size
// before it ran: before main nearly every word of 32 blocks of a size was set, and
// when the launch had ended one in four to one in two, with six to twelve of the
// 32 zeros all through (an iPhone 5 on iOS 9.0.2, libc.malloc.left). A guest that
// reads a member it never set may go one way on a zero and the other on anything
// else. calloc clears it as ever.
static bool mallocLeft() {
    static const bool on = [] {
        const char* v = getenv("IOS32_MALLOC_LEFT");
        return v && strcmp(v, "1") == 0;
    }();
    return on;
}

uint32_t GuestHeap::alloc(uint32_t size, FreedJustNow& mine) {
    auto held = take();
    if (const uint32_t block = mine.count ? again(size, mine) : 0) return block;
    const uint32_t block = allocLocked(size);
    const uint32_t bytes = quantum(size ? size : 1);
    if (block && bytes <= kTinyLimit && __builtin_expect(mallocLeft(), 0)) {
        auto* const words = reinterpret_cast<uint32_t*>(memory_->host(block));
        if (std::all_of(words, words + bytes / 4, [](uint32_t w) { return w == 0; })) {
            static constexpr uint32_t kFreed[4] = {0x30000000u, 0x30000000u, 1u, 1u << 16};
            for (uint32_t i = 0; i < bytes / 4; ++i) words[i] = kFreed[i % 4];
        }
    }
    return block;
}

void GuestHeap::free(uint32_t addr, FreedJustNow& mine) {
    auto held = take();
    freeLocked(addr);
    // Held back, and so nobody else's: the last one in.
    if (!quarantine_.empty() && quarantine_.back().addr == addr)
        mine.add(addr, quarantine_.back().size);
}

// A device's malloc kept the block freed last at hand and gave it to the next
// request of its size, malloc's or calloc's, on the same thread: 32 times of
// 32 at every size from 12 bytes to 300,000, with a request or a free of
// another size in between or not. Of two blocks of one size the one freed last
// came first, and the one freed first among the largest tiny blocks and the
// large ones (an iPhone 5 on iOS 9.0.2, libc.malloc.again).
//
// A guest leans on it without knowing: one frees a shape of its physics engine,
// makes another of the same size at once, and goes on naming it by the pointer
// it had to the first. There that was the new shape. Here, where a freed block
// is held back (see freeLocked), it was a dead one, and the engine's own
// assertion ended the first press of every button.
//
// Past a call that makes nothing it is the same: a method of the guest's own,
// one that answers a number or nothing, a retain, a call of OpenGL's -- 30 to 32
// times of 32 for each of twenty (libc.malloc.sends), what a framework takes and
// gives back in passing going back on top. A guest that asks a method of its own
// for a copy of a list twice, once for its beginning and once for its end, goes
// from the one to the other because the second copy lies where the first did.
//
// Past any other call the device's frameworks might have had the block -- after
// a string made and let go, a 12-, 84- or 200-byte block came back anything from
// 0 to 32 times of 32 -- so no guest could lean on it, and there the hold-back
// goes on doing what it is for.
//
// IOS32_FREED_AGAIN=0 holds every freed block back, as before.
uint32_t GuestHeap::again(uint32_t size, FreedJustNow& mine) {
    static const bool on = [] {
        const char* v = getenv("IOS32_FREED_AGAIN");
        return !v || strcmp(v, "0") != 0;
    }();
    if (!on) return 0;
    if (size == 0) size = 1;
    const uint32_t need = quantum(size);
    if (!need) return 0;
    const bool oldest_first = need == kTinyLimit || need >= quantum(kLargeAlloc);
    for (unsigned n = 0; n < mine.count; ++n) {
        const unsigned i = oldest_first ? n : mine.count - 1 - n;
        const uint32_t block = mine.blocks[i].addr;
        // A block memalign made may be off its size's own boundary.
        if (mine.blocks[i].size != need || (block & (alignmentFor(size) - 1))) continue;
        mine.drop(i);
        // Still held back? Another thread's frees may have pushed it out, and
        // then it is a hole's or somebody's. It is at the end of the line or
        // near it, unless other threads have freed a great deal since.
        constexpr size_t kLooks = 256;
        auto it = quarantine_.end();
        for (size_t looked = 0; it != quarantine_.begin() && looked < kLooks; ++looked) {
            --it;
            if (it->addr != block) continue;
            if (it->size != need) return 0;
            quarantine_.erase(it);
            quarantine_bytes_ -= need;
            quarantined_.erase(block);
            sizes_[block] = need;
            if (watching()) made_by_[block] = watch_lr;
            watchBlock("alloc-ag", block, need);
            // As any recycled block of a page or more: see placeLocked.
            if (need >= kPage) memset(memory_->host(block), 0, need);
            return block;
        }
        return 0;
    }
    return 0;
}

// Diagnostics, and they take the lock for the same reason the rest do: the
// progress line is printed by the main context while a guest thread may be
// inside malloc, and free_.size() read while another thread changes the
// container is not a wrong number, it is whatever the compiler decided to
// keep in a register. None of these is on any hot path.
uint32_t GuestHeap::used() const {
    std::lock_guard<std::mutex> held(lock_);
    return arenas_[0].used() + arenas_[1].used();
}
uint32_t GuestHeap::available() const {
    std::lock_guard<std::mutex> held(lock_);
    return capacity() - arenas_[0].used() - arenas_[1].used();
}
size_t GuestHeap::freeBlocks() const {
    std::lock_guard<std::mutex> held(lock_);
    return free_.size();
}
uint64_t GuestHeap::doubleFrees() const {
    std::lock_guard<std::mutex> held(lock_);
    return double_frees_;
}
uint64_t GuestHeap::strayFrees() const {
    std::lock_guard<std::mutex> held(lock_);
    return stray_frees_;
}
uint64_t GuestHeap::quarantineBytes() const {
    std::lock_guard<std::mutex> held(lock_);
    return quarantine_bytes_;
}

// See the declaration. What this is worth is what one session of an app that
// allocates the way Mono does leaves on these tables: a node of host malloc for
// every block still out and every block held back, and the buckets that index
// them -- some 219,000 entries and twelve megabytes for one measured session --
// kept for as long as the process lives, because the bridge is.
size_t GuestHeap::forgetBlocks() {
    auto held = take();
    const size_t n = sizes_.size() + quarantined_.size() + free_.size();
    // Swapped with empty ones rather than cleared: clear() keeps a hash
    // table's buckets and a vector's capacity, and for two hundred thousand
    // entries the buckets alone are nearly two megabytes.
    std::unordered_map<uint32_t, uint32_t>().swap(sizes_);
    std::unordered_map<uint32_t, uint32_t>().swap(made_by_);
    std::deque<Block>().swap(quarantine_);
    std::unordered_set<uint32_t>().swap(quarantined_);
    Holes().swap(free_);
    std::set<std::pair<uint32_t, uint32_t>>().swap(by_size_);
    quarantine_bytes_ = 0;
    return n;
}
// Whether this heap is internally consistent. See the declaration.
std::string GuestHeap::selfCheck() const {
    auto held = take();
    std::vector<Block> all;
    all.reserve(sizes_.size() + free_.size() + quarantine_.size());
    for (const auto& e : sizes_) all.push_back({e.first, e.second});
    const size_t live = all.size();
    for (const auto& f : free_) all.push_back({f.first, f.second});
    for (const auto& q : quarantine_) all.push_back(q);
    std::sort(all.begin(), all.end(),
              [](const Block& a, const Block& b) { return a.addr < b.addr; });
    std::string bad;
    unsigned overlaps = 0;
    for (size_t i = 1; i < all.size(); ++i) {
        if (all[i - 1].addr + all[i - 1].size <= all[i].addr) continue;
        if (++overlaps > 4) continue;
        char one[128];
        snprintf(one, sizeof one, "; %#x+%u meets %#x+%u", all[i - 1].addr,
                 all[i - 1].size, all[i].addr, all[i].size);
        bad += one;
    }
    // And the two lists of holes are one list: every hole is in the size
    // order under its own size, and nothing else is.
    size_t unlisted = by_size_.size() == free_.size() ? 0 : 1;
    for (const auto& f : free_) unlisted += by_size_.count({f.second, f.first}) ? 0 : 1;
    if (unlisted) bad += "; the holes' size order does not list what their address order does";
    char head[192];
    snprintf(head, sizeof head,
             "heap: %zu blocks handed out, %zu free, %zu held back, %u bytes "
             "used of %u; %u overlaps",
             live, free_.size(), quarantine_.size(),
             arenas_[0].used() + arenas_[1].used(), capacity(), overlaps);
    return std::string(head) + bad;
}

// Where an address sits, in words. See the declaration.
//
// Written for a fault report, which is why it answers about *any* address in
// the arena rather than only about the ones malloc handed out. When a guest
// dies reading an isa out of a heap address, the number alone cannot say
// whether the object is gone -- it once took a hand comparison against a thread
// stack allocated nearby, which then turned out to be the wrong comparison. The
// heap knows; it only had to be asked.
std::string GuestHeap::describe(uint32_t addr) const {
    // Which arena, before the lock and without it: where the two are is set
    // once, before any guest code runs.
    const Arena* const in = arenaOf(addr);
    if (!in) return {};
    auto held = take();

    auto plus = [&](uint32_t block, uint32_t total) {
        char at[64];
        snprintf(at, sizeof at, " of %u bytes at %#x", total, block);
        std::string out = at;
        if (addr != block) out += " +" + std::to_string(addr - block);
        return out;
    };

    // The block with the greatest address at or below this one, which is the
    // only block that can contain it. One pass; this runs once, on the way to
    // a report that ends the session.
    uint32_t best = 0, best_size = 0;
    for (const auto& e : sizes_) {
        if (e.first > addr || e.first < best) continue;
        best = e.first;
        best_size = e.second;
    }
    if (best && addr < best + best_size) return " is in a live block" + plus(best, best_size);

    // Freed, and the answer that matters. Quarantine first: a block that is
    // there is one the guest gave back recently enough that nothing else has
    // had it, so a pointer into it is a use-after-free and nothing else.
    for (const auto& q : quarantine_) {
        if (addr < q.addr || addr >= q.addr + q.size) continue;
        std::string out =
            " is in a freed block still held back" + plus(q.addr, q.size);
        // Only when the recording was armed, and only the halves it has.
        // IOS32_FREESITE is what arms it; a report without these lines is a
        // run that was not asked for them, not a block nobody freed.
        if (q.made || q.freed) {
            char sites[128];
            snprintf(sites, sizeof sites, " (asked for at %#x, freed at %#x%s",
                     q.made, q.freed, q.freed_up[0] ? " called from" : ")");
            out += sites;
            if (q.freed_up[0]) {
                snprintf(sites, sizeof sites, " %#x %#x)", q.freed_up[0], q.freed_up[1]);
                out += sites;
            }
        }
        return out;
    }
    // The hole with the greatest address at or below this one.
    if (auto f = free_.upper_bound(addr); f != free_.begin()) {
        --f;
        if (addr < f->first + f->second) return " is in freed heap" + plus(f->first, f->second);
    }

    if (addr >= in->next) return " is in heap the guest has never been handed";
    return " is in the heap, in no block this side is still holding";
}

bool GuestHeap::inLiveBlock(uint32_t addr) const {
    if (!arenaOf(addr)) return false;
    auto held = take();
    // As describe() finds it: the block with the greatest address at or
    // below this one is the only one that can hold it.
    uint32_t best = 0, best_size = 0;
    for (const auto& e : sizes_) {
        if (e.first > addr || e.first < best) continue;
        best = e.first;
        best_size = e.second;
    }
    return best && addr < best + best_size;
}

uint32_t GuestHeap::blockSize(uint32_t addr) const {
    auto held = take();
    // The table is keyed by the block, which is the pointer malloc handed
    // out: zero for any other address, a pointer into a block included, as
    // the device's malloc_size answered (libc.malloc.malloc_size:notABlock).
    // Swift sizes its string buffer by this less a header of its own, and
    // traps when the answer comes up negative.
    auto it = sizes_.find(addr);
    return it == sizes_.end() ? 0 : it->second;
}

// Said when the arena has actually moved, and from both places that move it.
//
// A guest can take its heap from single megabytes to 517 MB, and the first
// version of this looked only at malloc: it printed one line, naming the 1 GB
// request that came *after* the growth rather than the one that caused it. The
// arena had been moved by realloc growing a block in place at the end of it --
// a doubling buffer whose block happens to be last never has to move, so it
// never passes through the allocator's own path at all.
//
// IOS32_BIGALLOC=<bytes> lowers the bar for the first line; the default is a
// megabyte, which no ordinary object of these apps reaches and every decoded
// image does. The second needs no variable and costs a compare, which is the
// point: this happens about one session in two, and the sessions that matter
// are on a phone where nothing can be set.
void GuestHeap::noteArenaMoved(const char* how, uint32_t need) {
    static const uint32_t kSayAbove = [] {
        const char* v = getenv("IOS32_BIGALLOC");
        const unsigned long want = v ? strtoul(v, nullptr, 0) : 0;
        return want ? static_cast<uint32_t>(want) : 1024u * 1024u;
    }();
    // Both arenas' worth: the low one fills first and stops, and what the line
    // is for is how much the guest has taken, wherever it was cut from.
    const uint64_t used = static_cast<uint64_t>(arenas_[0].used()) + arenas_[1].used();
    static uint32_t said = 0;
    if (need >= kSayAbove && ++said <= 64) {
        NSLog(@"ios32: a guest %s of %u bytes (%.1f MB); the arena is %.1f MB "
              @"after it", how, need, need / 1048576.0, used / 1048576.0);
    }
    static uint64_t past = 0;
    constexpr uint64_t kStep = 32ull * 1024 * 1024;
    if (used / kStep > past / kStep) {
        NSLog(@"ios32: the guest arena is past %llu MB; the %s that took it "
              @"there asked for %u bytes",
              (unsigned long long)((used / kStep) * kStep / 1048576), how, need);
    }
    if (used > past) past = used;
}

// See the declaration. To the end of a megabyte, so that it moves once in one.
void GuestHeap::moveUsedAhead(Arena& a) {
    constexpr uint64_t kStep = 1u << 20;
    if (a.ahead) memset(memory_->host(a.ahead), 0, kPage);
    const uint64_t end = static_cast<uint64_t>(a.base) + a.size;
    uint64_t at = ((a.next + kUntouched + kPage + kStep - 1) & ~(kStep - 1)) - kPage;
    if (at + kPage > end) at = (end & ~static_cast<uint64_t>(kPage - 1)) - kPage;
    if (at < static_cast<uint64_t>(a.next) + kUntouched || at + kPage > end) {
        a.ahead = UINT32_MAX;  // the arena is all but used up, or smaller than this
        return;
    }
    a.ahead = static_cast<uint32_t>(at);
    uint8_t* page = static_cast<uint8_t*>(memory_->host(a.ahead));
    for (uint32_t i = 0; i < kPage; ++i) page[i] = static_cast<uint8_t>(i);
}

uint32_t GuestHeap::allocLocked(uint32_t size) {
    if (size == 0) size = 1;
    // The size the device would have handed out, not the size asked for.
    // iOS's allocator rounded a small request up to its 512-byte quantum and
    // a large one up to pages, and the slack that left behind every block is
    // room an overrun of the era landed in harmlessly. A guest's TBXML takes
    // its elements a hundred at a time and writes the hundred-and-first one
    // past the end of the array: on the phone that is inside the 384 bytes a
    // 3200-byte request was given beyond it, here it was the next block.
    const uint32_t rounded = quantum(size);
    // Rounding up a size close to 2^32 wraps, and a wrapped `need` of zero
    // would hand out a block occupying no bytes -- aliasing whatever is
    // allocated next, exactly. The guest never asks for four gigabytes on
    // purpose, but an underflowed length is a normal way for it to ask by
    // accident, and the answer to that is a failed allocation, not a pointer.
    if (!rounded) return 0;
    return placeLocked(rounded, alignmentFor(size));
}

// How many holes too short for a block's start a request looks past before
// it takes the smallest hole that holds it wherever it starts. See
// placeLocked.
static constexpr unsigned kAlignedLooks = 32;

uint32_t GuestHeap::placeLocked(uint32_t need, uint32_t align) {
    // Best fit, splitting the remainder back onto the free list. Handing out
    // a whole block regardless of how much was asked for loses the difference
    // for good: a four-megabyte hole satisfying a sixty-four byte request is
    // how a 256 MB arena ran out with most of it free.
    //
    // Best rather than first, because of what first fit does to a guest that
    // writes through a pointer it has already freed. The texture loader here
    // takes four megabytes for a decoded PNG and releases it; first fit then
    // hands the front of that same hole to the next thirty-two byte request,
    // which is a menu button's collision rectangle. One more sixteen-bit write
    // from the texture path and the rectangle is zeroes and the button is
    // dead. A real allocator would not have put them together, and neither
    // should this one: the smallest hole that fits keeps small objects out of
    // the memory large short-lived buffers just gave back.
    //
    // And a block starts where the device's would have: a small one on 512
    // bytes, a large one on a page (alignmentFor), a memalign'd one on what
    // it asked. iOS's malloc takes anything past its small sizes straight
    // from the VM system, so the pointer it returns is page-aligned, and
    // code of the era leaned on that without saying so. A guest that mallocs
    // 1 MB + 0x1010 and puts its own arena at p + 0x1000 + (p & 0xfff) fits
    // only when p is a page. Handed a 16-byte-aligned block, its arena runs
    // up to 0xfff bytes past the end, over the next block. `lead` is how far
    // into a hole the block has to start to fall on its boundary; what is
    // left in front goes back on the free list. Every hole starts on sixteen
    // bytes and is a multiple of sixteen long, so the lead is too.
    auto leadFor = [align](uint32_t at) -> uint32_t { return (0u - at) & (align - 1); };
    //
    // Which hole: the smallest that holds the block, and of those the lowest.
    // Read off the size order, where that hole is the first one at or past
    // `need` -- for a block on a boundary past sixteen bytes, the first such
    // one that still holds it once it starts on its boundary, which takes
    // more of some holes than of others. A hole `need + align - 16` long
    // holds it wherever it starts, and the ones shorter than that and too
    // short for their start are looked past -- kAlignedLooks of them, and
    // then the first of the long ones is taken: holes freed by tiny blocks
    // can be many, and every one of them the wrong length for a 512-byte
    // block's start would otherwise be read for every small request. The
    // address order used to be read from end to end for it, every hole
    // compared, and m32run --heap-holes holds this to that reading, bound
    // and all.
    auto pick = by_size_.lower_bound({need, 0u});
    if (align > 16) {
        const uint64_t sure = static_cast<uint64_t>(need) + align - 16;
        for (unsigned looked = 0; pick != by_size_.end() && pick->first < sure &&
                                  pick->first < static_cast<uint64_t>(need) + leadFor(pick->second);) {
            if (++looked == kAlignedLooks) {
                pick = sure > 0xFFFFFFFFull ? by_size_.end()
                                            : by_size_.lower_bound({static_cast<uint32_t>(sure), 0u});
                break;
            }
            ++pick;
        }
    }
    if (pick != by_size_.end()) {
        Holes::iterator hole = free_.find(pick->second);
        const uint32_t at = hole->first;
        const uint32_t lead = leadFor(at);
        uint32_t block = at + lead;
        uint32_t have = hole->second - lead;
        uint32_t rest = have - need;
        // The front of the hole stays free; the rest of it follows.
        if (lead) holeResize(hole, lead);
        // What is left of the hole stays free, down to sixteen bytes. Taken
        // into the block instead -- "too small to be worth keeping" -- they
        // made it larger than any block the device handed out: malloc_size
        // answered 3600 for a 3200-byte request that landed in a 3616-byte
        // hole, where the size class is 3584. The scrap waits on the list
        // for a tiny request or for a neighbour to be freed and take it back;
        // see release.
        if (rest) {
            if (lead) holePut(std::next(hole), block + need, rest);
            else holeCut(hole, block + need, rest);
        } else if (!lead) {
            holeTake(hole);
        }
        sizes_[block] = need;
        if (watching()) made_by_[block] = watch_lr;
        watchBlock("alloc-fl", block, need);
        // Large recycled blocks are handed out zeroed. On real iOS a large
        // malloc comes from fresh VM pages, and the guest leans on that: its
        // label renderer allocates a bitmap per text texture and never clears
        // it, so a recycled dirty block here showed the PREVIOUS label's
        // pixels underneath the new one -- "Total Score" and "PLAY AGAIN"
        // merged on the result screen, same-size buffers being exactly the
        // ones best fit pairs up. Small blocks keep whatever the last small
        // block there left, as they would on the device; what a large block
        // held was zeroed when it was let go (see release).
        if (need >= 4096) memset(memory_->host(block), 0, need);
        return block;
    }
    // In 64 bits, because both sides of it wrap in 32. `need` is the guest's
    // own request rounded up, and a guest asks for absurd sizes as a matter of
    // course -- an underflowed length is a normal way for it to ask by
    // accident, which is what the check in allocLocked is for. A 2.9 GB
    // request against a bump pointer 8 MB into a 768 MB arena made
    // `next + need` wrap to something small, so the arena looked to have room
    // and malloc answered with a pointer: the block ran off the end of the
    // heap and `next` itself wrapped, after which every later allocation was
    // at an address the heap did not own. Found by driving the allowlist from
    // four threads with a guest pointer where the size goes, which is exactly
    // the kind of argument a guest arrives with.
    //
    // The low arena first, and the one above it when this block does not fit
    // in what the low one has left. Each block is asked separately, so a
    // request too large for the low arena's remainder leaves that remainder
    // for the smaller ones that follow, and the arena above is entered at all
    // only by a guest that has used the low one up -- as a device's heap went
    // above its shared region only once everything below was taken.
    for (Arena& a : arenas_) {
        const uint32_t lead = leadFor(a.next);
        if (static_cast<uint64_t>(a.next) + lead + need >
            static_cast<uint64_t>(a.base) + a.size) continue;
        if (lead) {
            // The bytes in front of the boundary go on the free list, not to
            // waste.
            const uint32_t front = a.next;
            a.next += lead;
            release(Block{front, lead});
        }
        uint32_t block = a.next;
        a.next += need;
        usedAhead(a);
        noteArenaMoved("allocation", need);
        sizes_[block] = need;
        if (watching()) made_by_[block] = watch_lr;
        live_ += need;
        watchBlock("alloc-nw", block, need);
        return block;
    }
    return 0;
}

// What szone_memalign, the 32-bit iOS allocator's, made of a request. An
// alignment no stricter than sixteen is an ordinary block. A tiny request
// whose span -- size + alignment - 1 -- is tiny too is a tiny block of the
// size, cut from a span on the boundary; a small one stricter than 512 is
// a small block, at least 512 bytes, on its boundary; a large one stricter
// than a page is a large block of at least the small sizes' end. What an
// iPhone 5 on iOS 9.0.2 answered (libc.malloc.posix_memalign:<a>,<n>): 32
// and 1 byte is a block of 16, 512 and 1 is 512, 4096 and 1 is 512, 16384
// and 1 is 16384.
GuestHeap::Placement GuestHeap::memalignBlock(uint32_t alignment, uint32_t size) {
    if (size == 0) size = 1;
    const uint64_t span = static_cast<uint64_t>(size) + alignment - 1;
    auto up = [](uint64_t v, uint64_t q) -> uint32_t {
        const uint64_t r = (v + q - 1) & ~(q - 1);
        return r > 0xFFFFF000ull ? 0u : static_cast<uint32_t>(r);
    };
    if (alignment <= 16) return {quantum(size), alignmentFor(size)};
    if (span <= kTinyLimit) return {up(size, 16), alignment};
    if (size > kTinyLimit && alignment <= kSmallQuantum) return {quantum(size), alignmentFor(size)};
    if (span < kLargeAlloc) {
        const uint32_t small = size <= kTinyLimit ? kTinyLimit + 16 : size;
        return {up(small, kSmallQuantum), alignment};
    }
    if (size >= kLargeAlloc && alignment <= kPage) return {quantum(size), kPage};
    return {up(size < kLargeAlloc ? kLargeAlloc : size, kPage), alignment > kPage ? alignment : kPage};
}

uint32_t GuestHeap::memalign(uint32_t alignment, uint32_t size) {
    const Placement p = memalignBlock(alignment, size);
    if (!p.bytes) return 0;
    auto held = take();
    return placeLocked(p.bytes, p.alignment);
}

// szone_valloc: the small sizes and below a page's memalign, a large one
// whole pages, which a large block is.
uint32_t GuestHeap::valloc(uint32_t size) {
    if (size < kLargeAlloc) return memalign(kPage, size);
    return alloc(size);
}

void GuestHeap::freeLocked(uint32_t addr) {
    if (!addr) return;
    // In an arena, and in the part of it that has ever been handed out:
    // anything else is not this heap's to take back.
    const Arena* const in = arenaOf(addr);
    if (!in || addr >= in->next) return;
    const uint32_t block = addr;
    auto sz = sizes_.find(block);
    if (sz == sizes_.end()) {
        // Either a pointer from somewhere else entirely, or one this heap has
        // already taken back. Both are safe to ignore and neither is safe to
        // act on: acting on it is what puts live memory on the free list.
        ++stray_frees_;
        return;
    }
    uint32_t size = sz->second;
    if (size == 0 || block + size > in->next) return;
    watchBlock("free", block, size);
    sizes_.erase(sz);
    // Who had it and who gave it back, for as long as it is held back. Both
    // are zero unless the recording is armed; see watch_lr.
    uint32_t made = 0;
    if (!made_by_.empty()) {
        auto mb = made_by_.find(block);
        if (mb != made_by_.end()) {
            made = mb->second;
            made_by_.erase(mb);
        }
    }
    const uint32_t freed = watching() ? watch_lr : 0u;

    // Held back rather than reused immediately. The guest writes through
    // pointers it has already freed -- the texture loader releases a decoded
    // PNG and keeps writing sixteen-bit pixels into it, and CRI's movie work
    // area is carved out of memory the sound loader has just given up -- and
    // none of that matters until the bytes belong to someone else. Handing a
    // block straight back to the next request is what makes it matter: a
    // thirty-two byte collision rectangle lands at the front of a four
    // megabyte hole the texture path is still writing into, and the button
    // dies. Delaying reuse costs address space, of which there is a great deal
    // more than there is time to find every one of the guest's stale pointers.
    //
    // How much of it is the launcher's to say -- "Delayed memory reuse" in Settings --
    // because "a great deal more" is not unlimited: the arenas are 980 MB
    // between them and a guest can fill that.
    const uint64_t budget = quarantineBudget();
    if (budget) {
        if (!quarantined_.insert(block).second) {
            ++double_frees_;
            return;
        }
        Block held{block, size, made, freed};
        if (freed) {
            held.freed_up[0] = watch_up[0];
            held.freed_up[1] = watch_up[1];
        }
        quarantine_.push_back(held);
        quarantine_bytes_ += size;
        while (quarantine_bytes_ > budget) {
            Block old_b = quarantine_.front();
            quarantine_.pop_front();
            quarantine_bytes_ -= old_b.size;
            quarantined_.erase(old_b.addr);
            release(old_b);
        }
        return;
    }
    release(Block{block, size, made, freed});
}

void setQuarantineBudget(uint64_t bytes) {
    if (quarantineEnv() >= 0) return;
    g_quarantine.store(bytes, std::memory_order_relaxed);
}

uint64_t quarantineBudget() {
    const long long env = quarantineEnv();
    return env >= 0 ? static_cast<uint64_t>(env)
                    : g_quarantine.load(std::memory_order_relaxed);
}

GuestHeap::Holes::iterator GuestHeap::holePut(Holes::iterator before, uint32_t addr,
                                              uint32_t size) {
    by_size_.emplace(size, addr);
    return free_.emplace_hint(before, addr, size);
}

GuestHeap::Holes::iterator GuestHeap::holeTake(Holes::iterator it) {
    by_size_.erase({it->second, it->first});
    return free_.erase(it);
}

// The nodes are kept and rewritten in both of these: a hole that changes is
// the common case -- every block cut from one -- and what it must not cost
// is a trip to the host's allocator and back.
void GuestHeap::holeResize(Holes::iterator it, uint32_t size) {
    auto node = by_size_.extract({it->second, it->first});
    node.value() = {size, it->first};
    by_size_.insert(std::move(node));
    it->second = size;
}

GuestHeap::Holes::iterator GuestHeap::holeCut(Holes::iterator it, uint32_t addr,
                                              uint32_t size) {
    auto by = by_size_.extract({it->second, it->first});
    by.value() = {size, addr};
    by_size_.insert(std::move(by));
    // Still between the same two neighbours: what is left of a hole is
    // inside what the hole was.
    const Holes::iterator after = std::next(it);
    auto node = free_.extract(it);
    node.key() = addr;
    node.mapped() = size;
    return free_.insert(after, std::move(node));
}

void GuestHeap::release(Block b) {
    const uint32_t block = b.addr, size = b.size;

    // Kept sorted by address and merged with its neighbours. Without merging a
    // run of adjacent frees stays a run of separate holes, and the next large
    // request goes to fresh memory even though the space is right there.
    // `it` is the first hole at or above the block.
    Holes::iterator it = free_.lower_bound(block);
    // A block that is already free must not go on the list again. The merge
    // below only joins ranges that touch end-to-start, so a second free of the
    // same pointer leaves two entries describing the same memory -- and then
    // two allocations succeed at the same address. One block, two owners,
    // whichever writes last wins: a menu button's collision rectangle
    // overwritten by a colour, a movie demuxer's object overwritten by a
    // decode buffer. Both look like wild corruption and neither is.
    //
    // Silently, because a guest that double-frees does it constantly and the
    // log is not the point; the counter is, and it is in the progress line.
    if ((it != free_.end() && it->first < block + size) ||
        (it != free_.begin() &&
         block < std::prev(it)->first + std::prev(it)->second)) {
        ++double_frees_;
        return;
    }
    // What a large block held does not outlive it. On the device a block past
    // LARGE_THRESHOLD was the VM system's: it came as zero pages and went back
    // when it was freed, so nothing tiny or small was ever cut out of the
    // bytes it had held -- a small block was fresh, and zero, or held what
    // another small object had left in it. Here every size shares one arena
    // and best fit cuts small requests out of the holes large ones leave, so
    // without this a field a constructor never set reads a word of some large
    // buffer -- a pixel, for an index -- where the device gave it zero or a
    // small object's leftovers.
    //
    // Done here and not in freeLocked: this is where a block's hold-back is
    // over, so a write through a stale pointer before then still lands on the
    // bytes it expects and nobody else's. allocLocked goes on zeroing a large
    // block as it hands one out, because a hole holds small blocks'
    // leftovers as well.
    //
    // A block of quantum(kLargeAlloc) or more is a large block's and no
    // other's: a small block is its class's size, 15 KB at most, wherever
    // it was cut from.
    //
    // IOS32_LARGE_FREED_ZERO=0 leaves the bytes as they were.
    if (size >= quantum(kLargeAlloc) && largeFreedZeroOn())
        memset(memory_->host(block), 0, size);
    // The hole above it, if the block runs up to it, is taken into the
    // block; and then the block into the hole below, if that runs up to the
    // block, or onto the list as a hole of its own.
    uint32_t total = size;
    if (it != free_.end() && block + size == it->first) {
        total += it->second;
        it = holeTake(it);
    }
    if (it != free_.begin() && std::prev(it)->first + std::prev(it)->second == block) {
        --it;
        holeResize(it, it->second + total);
    } else {
        it = holePut(it, block, total);
    }
}

uint32_t GuestHeap::realloc(uint32_t addr, uint32_t size) {
    auto held = take();
    if (!addr) return allocLocked(size);
    if (size == 0) {
        // A block reallocated to no bytes is a new block of the smallest
        // size, and the old one freed: what Darwin's realloc and its zones
        // have always answered ("we choose to allocate a minimum size
        // object", and the original is only freed once that succeeded). This
        // freed the block and answered 0, which is the other answer the
        // standard allows and the one a guest written for Darwin reads as
        // the allocation having failed.
        const uint32_t fresh = allocLocked(0);
        if (fresh) freeLocked(addr);
        return fresh;
    }
    Arena* const in = arenaOf(addr);
    if (!in || addr >= in->next) return 0;
    const uint32_t block = addr;
    auto sz = sizes_.find(block);
    if (sz == sizes_.end()) return 0;
    const uint32_t old = sz->second;
    if (!old || block + old > in->next) return 0;
    // Rounded as a fresh block would be, so a block kept or grown in place
    // has the slack one allocated at that size would have had.
    const uint32_t want = quantum(size);
    if (!want) return 0;
    if (want == old) return addr;

    // As the device's szone_realloc chose. A block's class -- tiny to 496
    // bytes, small to 15 KB, large past that -- is what its region was on
    // the device, and a block was kept, cut down or grown where it was only
    // within its class. Cut down where the new size is half the block or
    // less: the tail goes back, the block stays (realloc of a 32-byte block
    // to 8, of a 1024-byte block to 500, an iPhone 5 on iOS 9.0.2,
    // libc.malloc.realloc:<n>). Less than half smaller, the block is kept as
    // it is. A block cut to half or less into another class is moved, the
    // bytes copied that both hold: a 512-byte block reallocated to 250 bytes
    // is a 256-byte tiny block elsewhere.
    auto classOf = [](uint32_t bytes) { return bytes <= kTinyLimit ? 0 : bytes < kLargeAlloc ? 1 : 2; };
    const bool same_class = classOf(want) == classOf(old);
    if (want < old) {
        if (want > old / 2) return addr;
        if (same_class) {
            // The tail is a block of its own for as long as it takes to give
            // it back, which is held back like any other.
            sizes_[block] = want;
            sizes_[block + want] = old - want;
            watchBlock("shrink", block, want);
            freeLocked(block + want);
            return addr;
        }
        const uint32_t fresh = allocLocked(size);
        if (!fresh) return 0;
        memcpy(memory_->host(fresh), memory_->host(addr), size < old ? size : old);
        freeLocked(addr);
        return fresh;
    }

    // Grow in place if the space is there, the way a real allocator would.
    // Always moving is not a conservative choice here: the guest keeps second
    // pointers into buffers it has reallocated, and a move turns those into
    // stale pointers writing into memory nobody will read. It survived only
    // because the block it had just given up was usually handed straight back,
    // so the two pointers happened to coincide -- which stops being true the
    // moment freed memory is held back from reuse, and then the write goes
    // somewhere harmless and the data never appears where it is read. Into
    // another class too, which the device moved: what the device did with a
    // block that outgrew its class was never measured, and a guest that
    // keeps a second pointer is safe where it is.
    //
    // 64-bit for the same reason as the bump in placeLocked: `block + want`
    // wraps if the guest asked for something absurd.
    //
    // To the end of the block's own arena and no further. The last block of
    // the low arena, grown past what that arena has left, moves like any
    // block with something behind it -- to a hole, or to the arena above.
    if (block + old == in->next && static_cast<uint64_t>(block) + want <=
                                       static_cast<uint64_t>(in->base) + in->size) {
        in->next = block + want;
        usedAhead(*in);
        noteArenaMoved("block grown in place", want);
        live_ += want - old;
        sizes_[block] = want;
        watchBlock("grow-end", block, want);
        return addr;
    }
    // The hole that starts where the block ends, if there is one and the
    // two together are enough.
    if (Holes::iterator next = free_.find(block + old);
        next != free_.end() && old + next->second >= want) {
        uint32_t have = old + next->second;
        uint32_t rest = have - want;
        // As in placeLocked: what is left over stays a free block of its
        // own, and the block grown is the size its class says.
        if (rest) holeCut(next, block + want, rest);
        else holeTake(next);
        sizes_[block] = want;
        watchBlock("grow-nb", block, want);
        return addr;
    }

    uint32_t fresh = allocLocked(size);
    if (!fresh) return 0;
    memcpy(memory_->host(fresh), memory_->host(addr), old);
    freeLocked(addr);
    return fresh;
}

// ---------------------------------------------------------------- mmap

void GuestMappings::init(GuestMemory* memory, uint32_t base, uint32_t size) {
    memory_ = memory;
    base_ = base;
    size_ = size;
    used_ = 0;
    free_.assign(1, Span{base, size});
    live_.clear();
    shared_.clear();
    // A session's closed pages do not outlive it. The window is blanked
    // between sessions and that opens nothing of ours, but a harness that
    // makes a second bridge over the same memory has blanked nothing.
    for (uint32_t pg : closed_pages_) memory_->openPages(pg, static_cast<uint32_t>(memory_->hostPageSize()));
    closed_pages_.clear();
    none_.clear();
    pads_.clear();
    enforce_ = false;
    dropFiles();
}

void GuestMappings::take(uint32_t addr, uint32_t length) {
    for (size_t i = 0; i < free_.size(); ++i) {
        Span s = free_[i];
        if (addr < s.addr || addr + length > s.addr + s.size) continue;
        uint32_t head = addr - s.addr;
        uint32_t tail = (s.addr + s.size) - (addr + length);
        free_.erase(free_.begin() + i);
        if (tail) free_.insert(free_.begin() + i, Span{addr + length, tail});
        if (head) free_.insert(free_.begin() + i, Span{s.addr, head});
        return;
    }
}

void GuestMappings::give(uint32_t addr, uint32_t length) {
    Span s{addr, length};
    auto it = std::lower_bound(free_.begin(), free_.end(), s,
                               [](const Span& x, const Span& y) {
                                   return x.addr < y.addr;
                               });
    it = free_.insert(it, s);
    if (it + 1 != free_.end() && it->addr + it->size == (it + 1)->addr) {
        it->size += (it + 1)->size;
        free_.erase(it + 1);
    }
    if (it != free_.begin() && (it - 1)->addr + (it - 1)->size == it->addr) {
        --it;
        it->size += (it + 1)->size;
        free_.erase(it + 1);
    }
}

uint32_t GuestMappings::map(uint32_t at, uint32_t length, bool zeroed) {
    if (!memory_ || length == 0) return 0;
    uint64_t want = (static_cast<uint64_t>(length) + kPageSize - 1) & ~static_cast<uint64_t>(kPageSize - 1);
    if (want > size_) {
        ++exhaustions_;
        return 0;
    }

    uint32_t addr = at & ~(kPageSize - 1);
    if (at) {
        // A fixed placement outside the arena is a request to map over memory
        // this has no say in -- the image, a stack, the malloc heap -- and
        // honouring it would hand out something already in use. Refused, so the
        // caller sees the failure at the call that made it.
        if (!owns(addr) || static_cast<uint64_t>(addr) + want > static_cast<uint64_t>(base_) + size_) {
            return 0;
        }
        // MAP_FIXED replaces whatever is there, which is how an aligned
        // allocation is trimmed to size and how a reservation is committed.
        unmap(addr, static_cast<uint32_t>(want));
        const uint32_t hp = static_cast<uint32_t>(memory_->hostPageSize());
        for (auto it = file_pages_.lower_bound(addr / hp * hp);
             it != file_pages_.end() && it->first < static_cast<uint64_t>(addr) + want;)
            keepAsACopy((it++)->first);
        take(addr, static_cast<uint32_t>(want));
    } else {
        size_t pick = free_.size();
        for (size_t i = 0; i < free_.size(); ++i) {
            if (free_[i].size >= want) {
                pick = i;
                break;
            }
        }
        if (pick == free_.size()) {
            ++exhaustions_;
            return 0;
        }
        addr = free_[pick].addr;
        take(addr, static_cast<uint32_t>(want));
    }

    live_[addr] = static_cast<uint32_t>(want);
    used_ += static_cast<uint32_t>(want);
    // Anonymous memory arrives zeroed, and a collector handed its nursery back
    // with the last generation's words still in it traces them as live
    // pointers. The arena is recycled, so this is the only thing that makes
    // that true. Unless the caller zeroes what it hands on itself, a page at a
    // time as it is used, which is what sbrk's reservation does: the whole of
    // it written at once would be all of it resident.
    if (zeroed) memset(memory_->host(addr), 0, want);
    return addr;
}

uint32_t GuestMappings::holeOnAHostPage(uint64_t length) const {
    const uint64_t hp = memory_->hostPageSize();
    for (const Span& s : free_) {
        const uint64_t at = (static_cast<uint64_t>(s.addr) + hp - 1) / hp * hp;
        if (at + length <= static_cast<uint64_t>(s.addr) + s.size) return static_cast<uint32_t>(at);
    }
    return 0;
}

uint32_t GuestMappings::mapClosed(uint32_t length) {
    if (!memory_ || length == 0) return 0;
    const uint64_t hp = memory_->hostPageSize();
    const uint64_t told =
        (static_cast<uint64_t>(length) + kPageSize - 1) & ~static_cast<uint64_t>(kPageSize - 1);
    const uint64_t want = (told + hp - 1) / hp * hp;
    if (want > size_) {
        ++exhaustions_;
        return 0;
    }
    const uint32_t addr = holeOnAHostPage(want);
    if (!addr) {
        ++exhaustions_;
        return 0;
    }
    take(addr, static_cast<uint32_t>(want));
    live_[addr] = static_cast<uint32_t>(want);
    used_ += static_cast<uint32_t>(want);
    // Zeroed like any other, because until something closes it for real it is
    // read as any other.
    memset(memory_->host(addr), 0, want);
    if (want > told) pads_[static_cast<uint32_t>(addr + told)] = static_cast<uint32_t>(addr + want);
    addNone(addr, static_cast<uint32_t>(addr + want));
    applyClosed(addr, addr + want);
    return addr;
}

void GuestMappings::addNone(uint32_t lo, uint32_t hi) {
    if (lo >= hi) return;
    // Everything the new range touches or abuts becomes one with it.
    auto it = none_.upper_bound(lo);
    if (it != none_.begin() && std::prev(it)->second >= lo) --it;
    while (it != none_.end() && it->first <= hi) {
        lo = std::min(lo, it->first);
        hi = std::max(hi, it->second);
        it = none_.erase(it);
    }
    none_[lo] = hi;
}

void GuestMappings::eraseNone(uint32_t lo, uint32_t hi) {
    if (lo >= hi || none_.empty()) return;
    auto it = none_.upper_bound(lo);
    if (it != none_.begin() && std::prev(it)->second > lo) --it;
    while (it != none_.end() && it->first < hi) {
        const uint32_t s = it->first, e = it->second;
        it = none_.erase(it);
        if (s < lo) none_[s] = lo;
        if (e > hi) it = none_.emplace(hi, e).first, ++it;
    }
}

void GuestMappings::applyClosed(uint64_t lo, uint64_t hi) {
    if (!memory_ || lo >= hi) return;
    const uint64_t hp = memory_->hostPageSize();
    for (uint64_t pg = lo / hp * hp; pg < hi; pg += hp) {
        bool want = false;
        if (enforce_) {
            // Wholly inside one closed range, or not closed at all: the
            // ranges are merged, so one range is the only way to be inside.
            auto it = none_.upper_bound(static_cast<uint32_t>(pg));
            want = it != none_.begin() && std::prev(it)->second >= pg + hp;
        }
        const uint32_t page = static_cast<uint32_t>(pg);
        // A file's pages open again only as the file was opened.
        if (file_pages_.count(page)) want = false;
        const bool is = closed_pages_.count(page) != 0;
        if (want == is) continue;
        if (want) {
            if (memory_->closePages(page, static_cast<uint32_t>(hp))) closed_pages_.insert(page);
        } else {
            memory_->openPages(page, static_cast<uint32_t>(hp));
            closed_pages_.erase(page);
        }
    }
}

void GuestMappings::protect(uint32_t addr, uint32_t length, bool none) {
    if (!memory_ || length == 0 || !owns(addr)) return;
    // Nothing to forget and nothing asked to be remembered: every mprotect a
    // guest makes that is not a guard comes through here too.
    if (!none && none_.empty()) return;
    const uint32_t lo = addr & ~(kPageSize - 1);
    const uint64_t end = std::min<uint64_t>(
        (static_cast<uint64_t>(addr) + length + kPageSize - 1) & ~static_cast<uint64_t>(kPageSize - 1),
        static_cast<uint64_t>(base_) + size_);
    const uint32_t hi = static_cast<uint32_t>(end);
    if (none) addNone(lo, hi);
    else eraseNone(lo, hi);
    applyClosed(lo, hi);
}

void GuestMappings::enforce(bool on) {
    if (on == enforce_) return;
    enforce_ = on;
    if (on) {
        for (const auto& [lo, hi] : none_) applyClosed(lo, hi);
    } else {
        const std::set<uint32_t> was = closed_pages_;
        for (uint32_t pg : was) applyClosed(pg, static_cast<uint64_t>(pg) + memory_->hostPageSize());
    }
}

bool GuestMappings::closedAt(uint32_t addr) const {
    if (closed_pages_.empty() || !memory_) return false;
    const uint32_t hp = static_cast<uint32_t>(memory_->hostPageSize());
    return closed_pages_.count(addr / hp * hp) != 0;
}

uint32_t GuestMappings::closedBytes() const {
    uint32_t n = 0;
    for (const auto& [lo, hi] : none_) n += hi - lo;
    return n;
}

bool GuestMappings::share(uint32_t at, uint32_t from, uint32_t length) {
    if (!memory_ || length == 0) return false;
    if (!owns(at) || !owns(from) ||
        static_cast<uint64_t>(at) + length > static_cast<uint64_t>(base_) + size_ ||
        static_cast<uint64_t>(from) + length > static_cast<uint64_t>(base_) + size_)
        return false;
    // A second view of other pages is not a page nothing may touch.
    if (!none_.empty()) {
        eraseNone(at, at + length);
        applyClosed(at, static_cast<uint64_t>(at) + length);
    }
    if (!memory_->sharePages(at, from, length)) return false;
    shared_.push_back(Span{at, length});
    shared_.push_back(Span{from, length});
    return true;
}

uint32_t GuestMappings::mapHost(const void* host, uint32_t length) {
    if (!memory_ || !host || length == 0) return 0;
    const uint64_t hp = memory_->hostPageSize();
    const uintptr_t from = reinterpret_cast<uintptr_t>(host);
    const uint32_t into = static_cast<uint32_t>(from % hp);
    const uint64_t want = (into + static_cast<uint64_t>(length) + hp - 1) / hp * hp;
    // Room for the pages wherever the arena has it, and what is over on
    // either side of them given back.
    if (want + hp > size_) return 0;
    const uint32_t wide = map(0, static_cast<uint32_t>(want + hp), false);
    if (!wide) return 0;
    const uint32_t at = static_cast<uint32_t>((wide + hp - 1) / hp * hp);
    if (at > wide) unmap(wide, at - wide);
    if (wide + hp > at) unmap(static_cast<uint32_t>(at + want), static_cast<uint32_t>(wide + hp - at));
    if (!memory_->shareHostPages(at, reinterpret_cast<const void*>(from - into), static_cast<uint32_t>(want))) {
        unmap(at, static_cast<uint32_t>(want));
        return 0;
    }
    shared_.push_back(Span{at, static_cast<uint32_t>(want)});
    return at + into;
}

void GuestMappings::unmapHost(uint32_t at, uint32_t length) {
    if (!memory_ || !at || length == 0) return;
    const uint64_t hp = memory_->hostPageSize();
    const uint32_t first = static_cast<uint32_t>(at / hp * hp);
    unmap(first, static_cast<uint32_t>((static_cast<uint64_t>(at) + length + hp - 1) / hp * hp - first));
}

uint32_t GuestMappings::mapFile(int fd, uint64_t offset, uint32_t length, bool write, int* error) {
    *error = EINVAL;
    if (!memory_ || length == 0 || offset % kPageSize) return 0;
    const uint64_t hp = memory_->hostPageSize();
    const uint32_t into = static_cast<uint32_t>(offset % hp);
    const uint64_t told =
        (static_cast<uint64_t>(length) + kPageSize - 1) & ~static_cast<uint64_t>(kPageSize - 1);
    const uint64_t want = (into + told + hp - 1) / hp * hp;
    const uint32_t at = want > size_ ? 0 : holeOnAHostPage(want);
    if (!at) {
        ++exhaustions_;
        *error = ENOMEM;
        return 0;
    }
    if (!memory_->filePages(at, fd, offset - into, static_cast<uint32_t>(want), write)) {
        *error = errno;
        return 0;
    }
    take(at, static_cast<uint32_t>(want));
    live_[at + into] = static_cast<uint32_t>(told);
    used_ += static_cast<uint32_t>(told);
    for (uint64_t pg = at; pg < at + want; pg += hp) file_pages_[static_cast<uint32_t>(pg)] = write;
    return at + into;
}

bool GuestMappings::syncFiles(uint32_t addr, uint32_t length, int flags) {
    const uint32_t hp = memory_ ? static_cast<uint32_t>(memory_->hostPageSize()) : 0;
    if (!hp || file_pages_.empty()) return true;
    const uint64_t end = static_cast<uint64_t>(addr) + length;
    for (auto it = file_pages_.lower_bound(addr / hp * hp); it != file_pages_.end() && it->first < end;) {
        const uint32_t from = it->first;
        uint64_t to = from;
        for (; it != file_pages_.end() && it->first == to && to < end; ++it) to += hp;
        if (::msync(memory_->host(from), static_cast<size_t>(to - from), flags) != 0) return false;
    }
    return true;
}

bool GuestMappings::openFilesToWrites(uint32_t addr, uint32_t length) {
    const uint32_t hp = memory_ ? static_cast<uint32_t>(memory_->hostPageSize()) : 0;
    if (!hp || file_pages_.empty()) return true;
    const uint64_t end = static_cast<uint64_t>(addr) + length;
    for (auto it = file_pages_.lower_bound(addr / hp * hp); it != file_pages_.end() && it->first < end; ++it) {
        if (it->second) continue;
        if (!memory_->openPages(it->first, hp)) return false;
        it->second = true;
    }
    return true;
}

void GuestMappings::dropFiles() {
    if (!memory_) return;
    for (const auto& [page, write] : file_pages_)
        memory_->freshPages(page, static_cast<uint32_t>(memory_->hostPageSize()));
    file_pages_.clear();
}

bool GuestMappings::anyLive(uint64_t lo, uint64_t hi) const {
    auto it = live_.lower_bound(static_cast<uint32_t>(hi));
    if (it == live_.begin()) return false;
    --it;
    return static_cast<uint64_t>(it->first) + it->second > lo;
}

void GuestMappings::giveBack(uint32_t lo, uint32_t hi) {
    const uint32_t hp = static_cast<uint32_t>(memory_->hostPageSize());
    uint64_t at = lo;
    for (auto it = file_pages_.lower_bound(lo / hp * hp); it != file_pages_.end() && it->first < hi;) {
        const uint32_t page = it->first;
        if (page > at) give(static_cast<uint32_t>(at), static_cast<uint32_t>(page - at));
        // As many of them as lie side by side and are done with, at once.
        uint64_t end = page;
        while (it != file_pages_.end() && it->first == end && end < hi && !anyLive(end, end + hp)) {
            it = file_pages_.erase(it);
            end += hp;
        }
        if (end > page) {
            memory_->freshPages(page, static_cast<uint32_t>(end - page));
            give(page, static_cast<uint32_t>(end - page));
        } else {
            end += hp;
            ++it;
        }
        at = end;
    }
    if (at < hi) give(static_cast<uint32_t>(at), static_cast<uint32_t>(hi - at));
}

void GuestMappings::keepAsACopy(uint32_t page) {
    const uint32_t hp = static_cast<uint32_t>(memory_->hostPageSize());
    std::vector<uint8_t> now(hp);
    // Read by the kernel: past the end of the file there is nothing to read,
    // and a load there is a fault.
    vm_size_t got = 0;
    vm_read_overwrite(mach_task_self(), reinterpret_cast<vm_address_t>(memory_->host(page)), hp,
                      reinterpret_cast<vm_address_t>(now.data()), &got);
    memory_->freshPages(page, hp);
    memcpy(memory_->host(page), now.data(), hp);
    file_pages_.erase(page);
    for (uint64_t g = page; g < static_cast<uint64_t>(page) + hp; g += kPageSize)
        if (!anyLive(g, g + kPageSize)) give(static_cast<uint32_t>(g), kPageSize);
}

bool GuestMappings::unmap(uint32_t addr, uint32_t length) {
    if (!memory_ || length == 0) return true;
    uint32_t lo = addr & ~(kPageSize - 1);
    uint64_t hi = (static_cast<uint64_t>(addr) + length + kPageSize - 1) & ~static_cast<uint64_t>(kPageSize - 1);
    if (!owns(lo) || hi > static_cast<uint64_t>(base_) + size_) return false;

    // What goes back is open again, before anything else touches it: the
    // next hand-out of these addresses is zeroed through the host's own
    // pointer, and a page still closed there is a fault with no guest to give
    // it to. The padding of a span mapClosed placed goes with the end of what
    // the guest was told it had, since the guest cannot name it.
    if (!none_.empty() || !pads_.empty()) {
        for (auto it = pads_.upper_bound(lo); it != pads_.end() && it->first <= hi;) {
            hi = std::max<uint64_t>(hi, it->second);
            it = pads_.erase(it);
        }
        eraseNone(lo, static_cast<uint32_t>(hi));
        applyClosed(lo, hi);
    }

    // A range whose pages another shares gets pages of its own back as it
    // goes, or the next hand-out of these addresses would still write into
    // the other range. Whole host pages, which is what share() made; a
    // partial host page at either end is left as it is.
    if (!shared_.empty()) {
        const uint64_t hp = memory_->hostPageSize();
        std::vector<Span> kept;
        for (const Span& s : shared_) {
            const uint64_t s_lo = s.addr, s_hi = static_cast<uint64_t>(s.addr) + s.size;
            const uint64_t c_lo = std::max<uint64_t>(s_lo, lo), c_hi = std::min<uint64_t>(s_hi, hi);
            if (c_lo >= c_hi) {
                kept.push_back(s);
                continue;
            }
            const uint64_t f_lo = (c_lo + hp - 1) / hp * hp, f_hi = c_hi / hp * hp;
            if (f_hi > f_lo)
                memory_->freshPages(static_cast<uint32_t>(f_lo), static_cast<uint32_t>(f_hi - f_lo));
            if (c_lo > s_lo) kept.push_back(Span{s.addr, static_cast<uint32_t>(c_lo - s_lo)});
            if (s_hi > c_hi)
                kept.push_back(Span{static_cast<uint32_t>(c_hi), static_cast<uint32_t>(s_hi - c_hi)});
        }
        shared_.swap(kept);
    }

    // Every live span the range touches, whole or in part. A partial unmap
    // leaves the remainder mapped, which is what mono_valloc_aligned is doing
    // when it gives back the head and tail of an over-allocation.
    auto it = live_.lower_bound(lo);
    if (it != live_.begin()) {
        auto before = std::prev(it);
        if (static_cast<uint64_t>(before->first) + before->second > lo) it = before;
    }
    while (it != live_.end() && it->first < hi) {
        uint32_t s = it->first, e = s + it->second;
        uint32_t cut_lo = std::max(s, lo);
        uint32_t cut_hi = static_cast<uint32_t>(std::min<uint64_t>(e, hi));
        live_.erase(it);
        if (cut_lo > s) live_[s] = cut_lo - s;
        if (e > cut_hi) live_[cut_hi] = e - cut_hi;
        giveBack(cut_lo, cut_hi);
        used_ -= cut_hi - cut_lo;
        it = live_.upper_bound(cut_lo);
    }
    return true;
}
