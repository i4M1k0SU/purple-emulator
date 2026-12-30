#include "ios32/image.h"

#include <atomic>

#include "ios32/standins.h"

#include <fcntl.h>
#include <mach/vm_statistics.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <functional>
#include <mutex>
#include <optional>
#include <unordered_map>

#include "ios32/ir.h"
#include "ios32/rust/image.h"

namespace ios32 {

namespace {

// The address space an image was mapped into, kept once the image is gone, so
// that the next image -- whichever app it belongs to -- goes back into it
// instead of having to find a fresh run of address space as long as itself.
//
// An image is one private file mapping, and the largest staged are 150 to 200
// MB: one contiguous run each. A phone gives the process too little address
// space for two of the guest's 4 GiB reservations, so with one taken, what is
// left is where every image after the first has to fit -- beside the host
// heap, every framework's own reservations, and whatever the sessions before
// left in it. A large image can find the end of it. On the phone one
// was launched after five sessions of four other apps in one process, and both
// tries stopped at "boot: opening image" with nothing after: an image of some
// 160 MB, where the three apps launched after it -- a few MB to a few tens of
// MB -- opened without complaint. In a process of its own it opens and runs.
//
// Kept reserved and nothing more: PROT_NONE, no pages, so it costs address
// space and no memory -- and address space is exactly the thing an image needs
// and was failing to get. The largest image seen is what is kept, because the
// point is that anything up to that size always fits; a room too small for the
// image being opened is given up first, so the fresh mapping that image then
// needs has that much more to choose from.
struct ImageRoom {
    std::mutex lock;
    uint8_t* base = nullptr;
    size_t size = 0;     // whole pages
    bool taken = false;  // an image is mapped into it now
};

ImageRoom& imageRoom() {
    // Never destroyed: an Image can be released during exit, after statics
    // with destructors have run.
    static ImageRoom* room = new ImageRoom();
    return *room;
}

size_t wholePages(size_t n) {
    const size_t page = static_cast<size_t>(getpagesize());
    return (n + page - 1) & ~(page - 1);
}

// The room's reservations, named the way the guest's window is: an anonymous
// mapping's fd is its owner's tag. The image itself is a file mapping and has
// none to give.
const int kImageRoomTag = VM_MAKE_TAG(VM_MEMORY_APPLICATION_SPECIFIC_2);

// Turns [base, base+size) into a reservation, replacing whatever is mapped
// there. MAP_FIXED over our own range is what keeps the address ours across
// the change -- unmapping first would let any thread's next allocation have it.
bool reserveInPlace(uint8_t* base, size_t size) {
    void* p = mmap(base, size, PROT_NONE,
                   MAP_PRIVATE | MAP_ANON | MAP_FIXED | MAP_NORESERVE,
                   kImageRoomTag, 0);
    return p != MAP_FAILED;
}

// Lengthens the room to `whole` bytes where it stands, when the address space
// just past its end -- or, failing that, just before its start -- is free.
//
// A room too short for the image being opened used to be given up at once,
// and the image then needed a fresh run of its own as long as itself. On the
// phone that is the request that fails: an image of some 180 MB went into a
// fresh mapping because the room another of some 160 MB had left was too short,
// and the run a third of nearly 200 MB then needed was not there. Growing in
// place asks only for the difference, next to what is already ours.
//
// A hint and never MAP_FIXED: the range beside the room may belong to anyone,
// and a mapping that lands anywhere other than where it was asked for is given
// straight back.
bool growInPlace(ImageRoom& room, size_t whole) {
    if (whole <= room.size) return true;
    const size_t extra = whole - room.size;
    uint8_t* const after = room.base + room.size;
    void* p = mmap(after, extra, PROT_NONE,
                   MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, kImageRoomTag, 0);
    if (p == after) {
        room.size = whole;
        return true;
    }
    if (p != MAP_FAILED) munmap(p, extra);
    if (reinterpret_cast<uintptr_t>(room.base) <= extra) return false;
    uint8_t* const before = room.base - extra;
    p = mmap(before, extra, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE,
             kImageRoomTag, 0);
    if (p == before) {
        room.base = before;
        room.size = whole;
        return true;
    }
    if (p != MAP_FAILED) munmap(p, extra);
    return false;
}

}  // namespace

uint64_t imageRoomBytes() {
    ImageRoom& room = imageRoom();
    std::lock_guard<std::mutex> held(room.lock);
    return room.size;
}

const void* imageRoomBase() {
    ImageRoom& room = imageRoom();
    std::lock_guard<std::mutex> held(room.lock);
    return room.base;
}

// The image a packed file holds, in a file of its own, which is mapped in the
// packed one's place: what a device keeps is a fifth of an image, and an image
// is read in place. -1 when it could not be made, with errno and `err` saying
// why.
//
// A file and not memory, so that its pages are the system's to write out and
// take back, as an unpacked image's are, and count for nothing in the
// process's footprint. It has no name from before anything is in it, so it is
// gone with the process however that ends.
//
// It stays open while the image is mapped. Closing it has the system write
// all of it out there and then: on an iPad of 2016 the whole of a 209 MB image
// was opened in 0.31 s with the file left open and in 0.84 s with it closed,
// and in 0.49 s from an unpacked file.
int Image::expand(int packed, const std::string& path, std::string* err) {
    // Beside the packed one, where a file that size was written before.
    std::string at = path + ".XXXXXX";
    const int to = mkostemp(at.data(), O_CLOEXEC);
    struct stat st {};
    if (to < 0 || fstat(to, &st) != 0) {
        const int why = errno;
        if (err) *err = "expand image: " + std::string(strerror(why));
        if (to >= 0) {
            unlink(at.c_str());
            ::close(to);
        }
        errno = why;
        return -1;
    }
    unlink(at.c_str());
    uint8_t why[256];
    int error = 0;
    const size_t said = ios32_image_expand(packed, to, &error, why, sizeof why);
    if (said) {
        ::close(to);
        if (err) {
            *err = "expand image: " +
                   std::string(reinterpret_cast<const char*>(why), said < sizeof why ? said : sizeof why);
        }
        errno = error;
        return -1;
    }
    expanded_ = to;
    expanded_dev_ = st.st_dev;
    expanded_ino_ = st.st_ino;
    return to;
}

// Lets go of the file a packed image was expanded into, once nothing is mapped
// of it: emptied first, so that closing it writes nothing out.
//
// Only while the descriptor is still that file's. A guest can close any number
// it likes, and the number may be another file's by now.
void Image::giveUpExpanded() {
    if (expanded_ < 0) return;
    struct stat st {};
    if (fstat(expanded_, &st) == 0 && st.st_dev == expanded_dev_ && st.st_ino == expanded_ino_) {
        ftruncate(expanded_, 0);
        ::close(expanded_);
    }
    expanded_ = -1;
}

Image::~Image() {
    unmap();
    giveUpExpanded();
}

void Image::unmap() {
    if (!data_) return;
    uint8_t* base = const_cast<uint8_t*>(data_);
    ImageRoom& room = imageRoom();
    std::lock_guard<std::mutex> held(room.lock);
    if (in_room_) {
        // Back to a reservation, the whole of it: the image covered its start
        // and the rest has been reserved all along.
        if (!reserveInPlace(room.base, room.size)) {
            munmap(room.base, room.size);
            room.base = nullptr;
            room.size = 0;
        }
        room.taken = false;
        return;
    }
    // A mapping of its own. It becomes the room if there is none, or if it is
    // larger than the one there is and that one is free to be given up.
    const size_t whole = wholePages(size_);
    if ((!room.base || (!room.taken && whole > room.size)) &&
        reserveInPlace(base, whole)) {
        if (room.base) munmap(room.base, room.size);
        room.base = base;
        room.size = whole;
        room.taken = false;
        return;
    }
    munmap(base, size_);
}

bool Image::open(const std::string& path, std::string* err) {
    int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0) {
        if (err) *err = "open " + path + ": " + strerror(errno);
        return false;
    }
    char magic[8] = {};
    if (pread(fd, magic, sizeof magic, 0) == ssize_t(sizeof magic) &&
        !memcmp(magic, "IOS32PAK", sizeof magic)) {
        const int whole = expand(fd, path, err);
        const int why = errno;
        ::close(fd);
        if (whole < 0) {
            errno = why;
            return false;
        }
        fd = whole;
    }
    struct stat st {};
    if (fstat(fd, &st) != 0) {
        if (err) *err = "fstat: " + std::string(strerror(errno));
        if (fd != expanded_) ::close(fd);
        return false;
    }
    // Writable, though the file is never written: the mapping is private, and
    // the interpreter clears a record's unverified flag in place the first time
    // control proves the address is code. Copy-on-write keeps that to the few
    // pages it actually touches.
    //
    // Into the room an earlier image left, when it is free and long enough.
    // See ImageRoom.
    const size_t want = static_cast<size_t>(st.st_size);
    void* p = MAP_FAILED;
    {
        ImageRoom& room = imageRoom();
        std::lock_guard<std::mutex> held(room.lock);
        // Too short, but perhaps not for long; see growInPlace.
        if (want && room.base && !room.taken && room.size < want) {
            growInPlace(room, wholePages(want));
        }
        if (want && room.base && !room.taken && room.size >= want) {
            p = mmap(room.base, want, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_FIXED, fd, 0);
            if (p != MAP_FAILED) {
                room.taken = true;
                in_room_ = true;
            } else {
                // A fixed mapping that failed may have taken the reservation
                // with it; whatever is left is given up rather than trusted.
                munmap(room.base, room.size);
                room.base = nullptr;
                room.size = 0;
            }
        } else if (room.base && !room.taken) {
            // Too short for this one, and with no room to grow. Given up
            // before the fresh mapping below rather than kept beside it: that
            // is address space the fresh one may need, and when this image
            // goes its own range is the larger room anyway.
            munmap(room.base, room.size);
            room.base = nullptr;
            room.size = 0;
        }
    }
    if (p == MAP_FAILED) {
        p = mmap(nullptr, want, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    }
    // Taken before the close, which is allowed to set it, and handed back in
    // errno on the way out: what the caller does next depends on which
    // failure this was. ENOMEM here is not a bad file. It is a process with no
    // single run of address space as long as the image, which on a phone is
    // what the sessions before this one leave behind. See ImageRoom.
    const int map_errno = errno;
    if (fd != expanded_) ::close(fd);
    if (p == MAP_FAILED) {
        if (err) {
            *err = "mmap image (" +
                   std::to_string(static_cast<long long>(st.st_size >> 20)) +
                   " MB): " + std::string(strerror(map_errno));
        }
        errno = map_errno;
        return false;
    }
    data_ = static_cast<const uint8_t*>(p);
    size_ = static_cast<size_t>(st.st_size);

    // What the file is asked before anything reads it is
    // rust/crates/ios32-image's: the magic, the version, and every table, a
    // segment's payload and the last string inside the file, each refused in a
    // sentence.
    uint8_t why[96];
    const size_t said = ios32_image_check(data_, size_, why, sizeof why);
    if (said) {
        if (err)
            err->assign(reinterpret_cast<const char*>(why), said < sizeof why ? said : sizeof why);
        return false;
    }
    hdr_ = reinterpret_cast<const ImageHeader*>(data_);
    // Where each record's fall-through successor is, answered once here so the
    // interpreter's loop never asks the pc map for it: a bit a record, set
    // when the instruction after it is the record after it in the array. The
    // rule is the crate's (linear_next): not after an instruction that can
    // change the instruction set, and never into a record of the other set.
    linear_.assign((hdr_->n_code + 7) / 8, 0);
    ios32_image_linear_next(data_ + hdr_->off_code, hdr_->n_code, data_ + hdr_->off_pcmap,
                            hdr_->n_pcmap, hdr_->pcmap_base, linear_.data(), linear_.size());
    return true;
}

const ImageSegment* Image::segments() const {
    return reinterpret_cast<const ImageSegment*>(data_ + hdr_->off_seg);
}
const ImageSection* Image::sections() const {
    return reinterpret_cast<const ImageSection*>(data_ + hdr_->off_sect);
}
const ImageBind* Image::binds() const {
    return reinterpret_cast<const ImageBind*>(data_ + hdr_->off_bind);
}
const uint32_t* Image::functionStarts() const {
    return reinterpret_cast<const uint32_t*>(data_ + hdr_->off_func);
}
const uint32_t* Image::initialisers() const {
    return reinterpret_cast<const uint32_t*>(data_ + hdr_->off_init);
}
const ImageExport* Image::exports() const {
    return reinterpret_cast<const ImageExport*>(data_ + hdr_->off_export);
}
const uint32_t* Image::rebases() const {
    return reinterpret_cast<const uint32_t*>(data_ + hdr_->off_rebase);
}
const Record* Image::code() const {
    return reinterpret_cast<const Record*>(data_ + hdr_->off_code);
}
const uint32_t* Image::pcmap() const {
    return reinterpret_cast<const uint32_t*>(data_ + hdr_->off_pcmap);
}

// The table is self-describing -- a count and then the entries -- so both of
// these check the offset and the count against the file's own size before
// handing anything back. Every other table here has its count in the header,
// where open() has already bounded it; this one's count is in the file, so it
// is read as data and not as a promise.
uint32_t Image::substitutionCount() const {
    const uint32_t off = hdr_->off_standin;
    if (!off || off + sizeof(uint32_t) > size_) return 0;
    uint32_t n;
    memcpy(&n, data_ + off, sizeof n);
    const uint64_t need = static_cast<uint64_t>(off) + sizeof(uint32_t) +
                          static_cast<uint64_t>(n) * sizeof(StandinEntry);
    return need <= size_ ? n : 0;
}

const StandinEntry* Image::substitutions() const {
    if (!substitutionCount()) return nullptr;
    return reinterpret_cast<const StandinEntry*>(data_ + hdr_->off_standin +
                                               sizeof(uint32_t));
}

std::string_view Image::str(uint32_t off) const {
    if (off >= hdr_->sz_str) return {};
    const char* s = reinterpret_cast<const char*>(data_ + hdr_->off_str + off);
    return std::string_view(s);
}

const ImageSection* Image::findSection(std::string_view seg, std::string_view sect) const {
    const ImageSection* v = sections();
    for (uint32_t i = 0; i < hdr_->n_sect; ++i) {
        if (str(v[i].seg_name_off) == seg && str(v[i].sect_name_off) == sect) return &v[i];
    }
    return nullptr;
}

// A number no image and no loader in this process will be given twice.
//
// One counter for both: they are never compared with each other, and one atomic
// is one fewer thing to get wrong than two. Starts at 1 so that 0 stays
// available as "no image" wherever a serial is stored beside one.
namespace {
std::atomic<uint64_t> g_serial{0};
}
uint64_t Image::nextSerial() {
    return g_serial.fetch_add(1, std::memory_order_relaxed) + 1;
}
uint64_t Loader::nextSerial() {
    return g_serial.fetch_add(1, std::memory_order_relaxed) + 1;
}

// ---------------------------------------------------------------- Loader

uint32_t Loader::libraryBase(std::string_view install_name) const {
    for (const auto& [name, base] : library_bases_)
        if (name == install_name) return base;
    return 0;
}

namespace {
// One image's segments, at a slide. Returns the highest address it reached, so
// the next library can start above it.
bool mapImage(const Image& img, uint32_t slide, GuestMemory& memory, uint32_t* end,
              std::string* err) {
    const ImageSegment* segs = img.segments();
    uint32_t top = 0;
    for (uint32_t i = 0; i < img.segmentCount(); ++i) {
        const ImageSegment& s = segs[i];
        const uint32_t at = s.vmaddr + slide;
        if (!memory.mapRange(at, s.vmsize, static_cast<int>(s.prot), err)) return false;
        if (s.data_size) {
            if (s.data_size > s.vmsize) {
                if (err) *err = "segment payload larger than its vm size";
                return false;
            }
            memory.writeBytes(at, img.payload(s.data_off), s.data_size);
        }
        top = std::max(top, at + s.vmsize);
    }
    // Every pointer the library holds into itself. A library is built at zero,
    // so each of these is an offset that has to become an address; the main
    // image is loaded where it was built and carries none.
    if (slide) {
        const uint32_t* rebases = img.rebases();
        for (uint32_t i = 0; i < img.rebaseCount(); ++i) {
            const uint32_t at = rebases[i] + slide;
            if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 4) {
                if (err) *err = "a rebase points outside the library";
                return false;
            }
            memory.write<uint32_t>(at, memory.read<uint32_t>(at) + slide);
        }
    }
    if (end) *end = top;
    return true;
}
}  // namespace

bool Loader::links(size_t of, size_t on) const {
    if (of >= images_.size() || on >= images_.size()) return false;
    const std::string_view name = images_[on].first->installName();
    if (name.empty()) return false;
    const Image& img = *images_[of].first;
    for (uint32_t i = 0; i < img.bindCount(); ++i)
        if (img.str(img.binds()[i].lib_off) == name) return true;
    return false;
}

std::vector<size_t> Loader::beginnings() const {
    std::vector<size_t> order;
    std::vector<bool> met(images_.size(), false);
    const std::function<void(size_t)> begin = [&](size_t k) {
        if (met[k]) return;
        met[k] = true;
        for (size_t j = 1; j < first_later_; ++j)
            if (!met[j] && links(k, j)) begin(j);
        if (images_[k].first->installName().substr(0, 8) != "libswift") order.push_back(k);
    };
    for (size_t k = 1; k < first_later_ && k < images_.size(); ++k) begin(k);
    if (!images_.empty()) begin(0);
    return order;
}

bool Loader::load(const Image& img, const Image* const* libs, size_t n_libs,
                  GuestMemory& memory, std::string* err, size_t n_injected, size_t n_later) {
    uint32_t main_top = 0;
    if (!mapImage(img, 0, memory, &main_top, err)) return false;

    // What a device had above the image; see imageSlack in the header.
    image_slack_ = {0, 0};
    {
        const char* v = getenv("IOS32_IMAGE_SLACK");
        const uint64_t host_page = memory.pageSize();
        const uint64_t from = (static_cast<uint64_t>(main_top) + host_page - 1) &
                              ~(host_page - 1);
        if (!(v && v[0] == '0' && !v[1]) && main_top &&
            from + kImageSlackSize <= kLibraryBase) {
            if (!memory.mapRange(static_cast<uint32_t>(from), kImageSlackSize,
                              kProtRead | kProtWrite, err))
                return false;
            image_slack_ = {static_cast<uint32_t>(from),
                            static_cast<uint32_t>(from) + kImageSlackSize};
        }
    }

    // The libraries, each above the last. A library is built at zero and slid
    // here; two of them at the same base would overlay each other's code.
    images_.clear();
    images_.emplace_back(&img, 0);
    injected_ = n_injected;
    std::vector<std::pair<const Image*, uint32_t>>& loaded = images_;
    uint32_t next = kLibraryBase;
    for (size_t i = 0; i < n_libs; ++i) {
        const Image* lib = libs[i];
        if (!lib) continue;
        const uint32_t page = static_cast<uint32_t>(memory.pageSize());
        const uint32_t slide = (next + page - 1) & ~(page - 1);
        if (slide + lib->header().vm_size > kLibraryBase + kLibrarySize) {
            if (err) *err = "no room left for another library";
            return false;
        }
        uint32_t top = 0;
        if (!mapImage(*lib, slide, memory, &top, err)) return false;
        loaded.emplace_back(lib, slide);
        library_bases_.emplace_back(std::string(lib->installName()), slide);
        next = top;
    }
    first_later_ = loaded.size() - std::min(n_later, loaded.size() - 1);

    // Whatever of the null page the first segment's host page dragged in with
    // it. __PAGEZERO is left out of the image so that a null dereference has
    // nothing to land on, but three of the four staged apps start __TEXT at
    // 0x1000 and an arm64 host's page is 16 KB, so mapRange rounds that down
    // over address zero and the page comes back readable. `ldr r1,[r0]` on a
    // null object then read 0 instead of faulting, and a Unity guest's
    // repaint branched to pc 0 -- a stop that names neither the
    // instruction that dereferenced nothing nor the field it wanted (it was
    // `ldr pc,[r1,#0x54]`, a Mono AOT virtual call). Writes here
    // already fault, because commit() gives the page __TEXT's own read-execute.
    // No guest load reads it any more: every one faults there first, as on a
    // device (setNullPageFaults). What the poison is for now is what the
    // host's side reads there -- the bridge's reads of guest memory, the
    // imports answered in the loop -- which then finds kNullPoison, and a
    // pointer it hands back faults at kNullPoison + the offset asked for.
    const uint32_t page = static_cast<uint32_t>(memory.pageSize());
    const uint32_t vm_base = img.header().vm_base;
    for (uint32_t a = vm_base - vm_base % page; a + 4 <= vm_base; a += 4) {
        memory.write<uint32_t>(a, kNullPoison);
    }

    // The trap page has to be readable: guest code loads the pointer out of
    // __lazy_symbol before branching to it, and a data import is dereferenced
    // outright. Reads land on a recognisable address, branches are caught by
    // isTrap(), and neither turns into a wild jump.
    if (!memory.mapRange(kTrapBase, 1u << 20, kProtRead, err)) return false;

    // Everything the libraries define, at the address it ended up. Built once
    // and asked by every bind in every image, this one included: a Swift app's
    // main binary is mostly calls into libswiftCore, and libswiftCore's own
    // binds reach back into Foundation through this side's traps.
    // The app's own libraries are read first and an injected one after, because
    // emplace keeps the first definition of a name and the app's own is the one
    // it was built against. `loaded` holds the main image, then the injected
    // libraries, then the app's -- so the second pass below skips exactly the
    // injected span and the first pass takes only it. See Loader::load.
    using Exported = std::unordered_map<std::string_view, uint32_t>;
    Exported exported;
    const size_t injected_end = 1 + n_injected;  // [0] is the main image
    auto take = [&](size_t from, size_t to, Exported& into) {
        for (size_t k = from; k < to && k < loaded.size(); ++k) {
            const auto& [lib, slide] = loaded[k];
            if (!lib->exportCount()) continue;
            const ImageExport* e = lib->exports();
            for (uint32_t i = 0; i < lib->exportCount(); ++i)
                into.emplace(lib->str(e[i].sym_off), e[i].addr + slide);
        }
    };
    take(injected_end, first_later_, exported);
    take(1, injected_end, exported);
    // And each image's own, made as something is first looked for in it.
    std::vector<std::optional<Exported>> each(loaded.size());
    // Where image `k` has the definition of `name` it was linked to find in
    // `lib`; null for what no image here defines. See Loader::load.
    auto definition = [&](size_t k, std::string_view name, std::string_view lib) -> const uint32_t* {
        auto in = [&](const Exported& where) -> const uint32_t* {
            const auto at = where.find(name);
            return at == where.end() ? nullptr : &at->second;
        };
        auto of = [&](size_t j) -> const uint32_t* {
            if (!each[j]) take(j, j + 1, each[j].emplace());
            return in(*each[j]);
        };
        if (k && lib == "main-executable") return of(0);
        if (k && lib == "flat-namespace") {
            // By the name alone, in the order they are loaded in: the app,
            // what was there at its launch, and then itself before another.
            const uint32_t* at = of(0);
            if (!at) at = in(exported);
            if (k < first_later_) return at;
            if (!at) at = of(k);
            for (size_t j = first_later_; !at && j < loaded.size(); ++j) at = of(j);
            return at;
        }
        if (lib == "self") {
            if (k >= first_later_)
                if (const uint32_t* at = of(k)) return at;
        } else if (!lib.empty()) {
            // The library the bind names, where two define the name. Nothing
            // linked names one that the app opens itself, and an injected one
            // of the same name displaces nothing.
            for (size_t j = injected_end; j < (k < first_later_ ? first_later_ : loaded.size()); ++j)
                if (loaded[j].first->installName() == lib)
                    if (const uint32_t* at = of(j)) return at;
        }
        return in(exported);
    };

    std::unordered_map<std::string, uint32_t> index_of;
    for (size_t k = 0; k < loaded.size(); ++k) {
    const auto& [image, slide] = loaded[k];
    const ImageBind* binds = image->binds();
    for (uint32_t i = 0; i < image->bindCount(); ++i) {
        ImageBind b = binds[i];
        b.addr += slide;
        const Image& img = *image;
        // Weak coalescing binds refer to symbols this image defines itself.
        // With one image loaded there is nothing to coalesce against, so the
        // value already in the slot -- left by the linker, or written there by
        // the lowering for a classic image whose slots start empty -- is the
        // right answer. Planting a trap over it instead is what sent
        // a guest's static initialiser storing into the trap page.
        if (b.flags & kBindWeakCoalesce) {
            coalesced_++;
            continue;
        }
        const std::string_view name = img.str(b.sym_off);
        // Some of what a library defines has to be answered here instead.
        // Swift's runtime reads objects and classes as memory, and an object
        // the guest holds from the host has none: only the bridge knows what
        // a token stands for. Left unresolved so it becomes a trap and
        // reaches the bridge, the same way a symbol nothing defines does.
        // What the guest hands these is often a token for a host object,
        // which has no first word to read: only this side knows what a token
        // stands for. The library's own address is remembered so the bridge
        // can hand back anything that really is the guest's.
        const bool bridge_must_answer =
            name == "_swift_getObjectType" ||
            name == "_swift_getObjCClassMetadata" ||
            name == "_swift_getMetatypeMetadata" ||
            name == "_swift_unknownRetain" ||
            name == "_swift_unknownRelease" ||
            name == "_swift_unknownRetain_n" ||
            name == "_swift_unknownRelease_n";
        // A library here defines it, so this is not an import at all: the
        // address goes straight in, plus whatever addend the slot was holding.
        const uint32_t* found = definition(k, name, img.str(b.lib_off));
        if (bridge_must_answer && found) {
            overridden_.emplace(std::string(name), *found);
        }
        if (!bridge_must_answer && found) {
            // Plus the addend the slot was holding -- but only where the slot
            // holds one. A lazy pointer starts out with the address of its
            // binding helper, which is not an addend and adding it lands the
            // guest eight megabytes past the end of every library, where it
            // stops on "no IR at pc".
            const uint32_t addend =
                (b.flags & kBindLazy) ? 0 : memory.read<uint32_t>(b.addr);
            if (addend) {
                static const bool watch = getenv("IOS32_BINDWATCH") != nullptr;
                if (__builtin_expect(watch, 0))
                    fprintf(stderr,
                            "ios32: cross-image bind %.*s at %#x carries "
                            "addend %#x\n",
                            static_cast<int>(name.size()), name.data(), b.addr,
                            addend);
            }
            memory.write<uint32_t>(b.addr, *found + addend);
            ++resolved_;
            continue;
        }
        // A weak import this host answers as absent rather than as a trap.
        //
        // A weak import is the app asking whether the system it is running on
        // has the function at all, and the address is the answer it tests.
        // Planting a trap says yes -- and yes is not always true here.
        //
        // CoreVideo's OpenGL ES texture cache is the case, and the only one so
        // far. It exists on this host, but what it attaches to is an
        // EAGLContext, and this side's ES 2.0 is Metal underneath: the cache
        // would be built on a context nothing draws through, and
        // CVOpenGLESTextureCacheCreateTextureFromImage then answers an error
        // for every frame. GPUImage asks exactly this question --
        // +supportsFastTextureUpload is `CVOpenGLESTextureCacheCreate != NULL`
        // -- and has a CPU path behind it: CVPixelBufferLockBaseAddress and
        // glTexImage2D, both of which this host answers whole. Saying no puts
        // it there. Saying yes cost a guest its camera: the upload failed,
        // GPUImage's own NSAssert fired, and the thread carrying the frame
        // died.
        //
        // Only where the image says the import is weak. A strong import bound
        // to null is a branch to zero, which is a fault and not an answer.
        if ((b.flags & kBindWeakImport) &&
            name.compare(0, 23, "_CVOpenGLESTextureCache") == 0) {
            memory.write<uint32_t>(b.addr, 0);
            ++absent_;
            continue;
        }
        std::string sym(name);
        auto [it, inserted] = index_of.emplace(sym, static_cast<uint32_t>(imports_.size()));
        if (inserted) {
            Import imp;
            imp.symbol = sym;
            imp.library = std::string(img.str(b.lib_off));
            imp.trap_addr = kTrapBase + it->second * kTrapStride;
            imp.weak_import = (b.flags & kBindWeakImport) != 0;
            imports_.push_back(std::move(imp));
        }
        Import& imp = imports_[it->second];
        // Taken before the trap goes over it: this is the only moment the
        // addend exists. See Import::addends.
        imp.addends.push_back(memory.read<uint32_t>(b.addr));
        imp.sites.push_back(b.addr);
        memory.write<uint32_t>(b.addr, imp.trap_addr);
    }
    }

    if (imports_.size() * kTrapStride >= (1u << 20)) {
        if (err) *err = "too many imports for the trap page";
        return false;
    }
    // Room for every trap trapForSymbol will ever add, taken now so that the
    // vector can never reallocate afterwards. importIndexForTrap and the
    // symbol lookup behind it are read from the interpreter's stop path, on
    // whatever thread is running guest code; a growth that moved the storage
    // under one of those readers would hand it a dangling Import. Reserving
    // makes appending safe against a concurrent reader, and import_count_
    // below is what makes the *count* safe.
    imports_.reserve(imports_.size() + kRuntimeTraps);
    import_count_.store(static_cast<uint32_t>(imports_.size()),
                        std::memory_order_release);
    // Under IOS32_BINDWATCH, that every slot still holds what was just put in
    // it. A bind that was written and then written over is indistinguishable
    // from one that never happened, and both end the same way -- the stub
    // loads the slot and branches into whatever is there.
    if (getenv("IOS32_BINDWATCH")) {
        unsigned said = 0;
        for (const Import& imp : imports_) {
            for (uint32_t site : imp.sites) {
                uint32_t now = memory.read<uint32_t>(site);
                if (now == imp.trap_addr || said >= 8) continue;
                ++said;
                fprintf(stderr,
                        "ios32: bind %s at %#x holds %#x, not the %#x it was "
                        "given\n",
                        imp.symbol.c_str(), site, now, imp.trap_addr);
            }
        }
        fprintf(stderr, "ios32: bindwatch: %u site(s) do not hold their trap\n",
                said);
    }
    return memory.commit(err);
}

std::string Image::arch() const {
    if (!hdr_) return {};
    switch (hdr_->cpu_subtype) {
        case 6: return "armv6";
        case 9: return "armv7";
        case 11: return "armv7s";
        default: break;
    }
    return "arm?" + std::to_string(hdr_->cpu_subtype);
}

uint32_t Loader::trapForSymbol(const std::string& sym) const {
    for (const Import& imp : imports_) {
        if (imp.symbol == sym) return imp.trap_addr;
    }
    // Refused once the reserve is spent as well as once the page is, and for
    // the same reason the page's own limit exists: the answer to "no room" is
    // a null function pointer, which is what alcGetProcAddress and dlsym are
    // specified to give for a name they do not have. Growing instead would
    // move the storage under a reader on another thread.
    if ((imports_.size() + 1) * kTrapStride >= (1u << 20) ||
        imports_.size() == imports_.capacity()) {
        // Said, once: the null this answers is called through unchecked as
        // often as not, and then the only trace is a jump to zero somewhere
        // nobody would think to connect with a lookup.
        static std::atomic<bool> said{false};
        if (!said.exchange(true)) {
            fprintf(stderr, "ios32: no room for a trap for %s; %zu imports, the "
                            "reserve is spent\n",
                    sym.c_str(), imports_.size());
        }
        return 0;
    }
    Import imp;
    imp.symbol = sym;
    imp.library = "runtime";
    imp.trap_addr = kTrapBase + static_cast<uint32_t>(imports_.size()) * kTrapStride;
    imp.weak_import = false;
    imports_.push_back(std::move(imp));
    // Published after the element is complete: a reader that sees the new
    // count is guaranteed by the release to see the Import behind it.
    import_count_.store(static_cast<uint32_t>(imports_.size()),
                        std::memory_order_release);
    return imports_.back().trap_addr;
}

void Loader::releaseTables() {
    // The count first, so that a trap asked about from here on is outside
    // the table whatever the vector is doing; see importIndexForTrap.
    import_count_.store(0, std::memory_order_release);
    decltype(imports_)().swap(imports_);
    decltype(images_)().swap(images_);
    decltype(library_bases_)().swap(library_bases_);
    decltype(overridden_)().swap(overridden_);
}

uint32_t Loader::importIndexForTrap(uint32_t addr) const {
    if (!isTrap(addr)) return UINT32_MAX;
    uint32_t idx = (addr - kTrapBase) / kTrapStride;
    // The atomic count rather than imports_.size(), because this runs on a
    // thread that is interpreting and trapForSymbol runs on one that is in the
    // bridge. Reading a size_t member while another thread writes it is a race
    // whatever the hardware does with it; this is the same bound, published.
    return idx < import_count_.load(std::memory_order_acquire) ? idx : UINT32_MAX;
}

}  // namespace ios32
