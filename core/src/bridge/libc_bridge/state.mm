// Part of core/src/bridge/libc_bridge.mm: file-scope state: the heap quarantine, the watches, and the tables of what the guest has open -- copyfile states, gz files, iconv and regex handles.
namespace {

// The launcher's quarantine depth and the environment's override of it. See
// the header, and GuestHeap::free for what the hold-back is for. Read on every
// free rather than latched into a static: one process runs many guests, and a
// static would have handed the second one the first one's number.
std::atomic<uint64_t> g_quarantine{48ull << 20};

// IOS32_QUARANTINE in bytes, or -1 when it is not set -- which is why this is
// signed: 0 is a value the environment can legitimately ask for.
long long quarantineEnv() {
    static const long long v = [] {
        const char* s = getenv("IOS32_QUARANTINE");
        return s ? static_cast<long long>(strtoull(s, nullptr, 0)) : -1;
    }();
    return v;
}

// How many file reads and seeks get a line. The default few say whether a load
// is under way or stopped before it started; IOS32_FILEWATCH=N buys the rest,
// which is what it takes to see a streamer walk its file to the end.
uint64_t fileWatchBudget() {
    static const uint64_t n = [] {
        const char* v = getenv("IOS32_FILEWATCH");
        return v ? strtoull(v, nullptr, 0) : 24;
    }();
    return n;
}

// Whether every file-backed mapping gets a line: which file, where in it, how
// long, and how many bytes each flush put back into it. Unbudgeted, unlike the
// mmap counter below it, because the mappings this names are few and the
// question it answers is about the last one rather than the first.
//
// It exists because of Realm, which hung a guest's whole UI without a single
// call failing. Realm builds its SharedInfo in a mapping of <name>.realm.lock
// and then reads init_complete back out of a fresh mapping of the same file;
// the copy this shim used to hand out meant the second mapping re-read a file
// nothing had been written to, so init_complete was always zero and
// DB::do_open's retry loop -- which is unbounded -- went round for ever.
// Nothing returned an error, so no errno diagnostic could have shown it. What
// shows it is seeing a mapping written through and flushed back with nothing,
// or never flushed at all.
bool mapWatch() {
    static const bool on = getenv("IOS32_MAPWATCH") != nullptr;
    return on;
}

// Host objects that a few of the shims below have to keep, behind handles the
// guest can hold.
//
// Same trick as LibcBridge's own file, directory and SQLite tables and for the
// same reason -- a host pointer does not fit in a guest word, and a range of
// its own per kind is what catches a handle of one kind handed to the shims of
// another. They live here rather than beside those because a copyfile state, a
// gzFile, an iconv descriptor and a compiled regex are what this one
// translation unit needs, and every other file that includes the bridge header
// would otherwise be made to drag in copyfile.h, zlib.h, iconv.h and regex.h
// to read it.
//
// Function-local statics rather than members for the same reason, with the
// consequences that carries written down rather than hidden: they outlive a
// session, so closeOpenFiles empties them at the end of one, and a second
// guest starts with the tables the first left behind rather than fresh ones.
// One guest runs at a time, and everything that touches these is answered
// inside the bridge's critical section -- malloc and free are the only shims
// that are not -- so there is no lock here either.
constexpr uint32_t kCopyfileStateBase = 0xF1004000u;
constexpr uint32_t kGzFileBase = 0xF1005000u;
constexpr uint32_t kIconvBase = 0xF1006000u;
constexpr uint32_t kRegexBase = 0xF1007000u;
constexpr uint32_t kIcuRegexBase = 0xF1008000u;
std::vector<copyfile_state_t>& copyfileStates() {
    static std::vector<copyfile_state_t> v;
    return v;
}
std::vector<gzFile>& gzFiles() {
    static std::vector<gzFile> v;
    return v;
}
// The host z_stream kept beside each of the guest's, and which of the two
// kinds it is: an inflate state is ended by inflateEnd and a deflate state by
// deflateEnd, and neither function frees the other's. The exception to the
// paragraph above is the lock: an init or an end of one stream may arrive
// while another thread's is looked up.
//
// Keyed on the stream's `state` word and not on where the guest's z_stream
// is. In zlib a stream *is* its state pointer: the z_stream is a plain struct
// the application may copy, and until 1.2.9 nothing in zlib asked where it
// was. A guest that inits a z_stream on its stack and memcpy()s it over one
// on its heap -- a seekable zip reader rewinding -- has moved the stream, and
// the next inflate() of the copy is that stream's. So each init writes a
// small guest block's address into the guest's `state`, as zlib writes its
// own allocation's, and that word is the key.
//
// `said` is how many inflate and deflate calls of this session have had
// their line; closeOpenFiles puts it back with the table, so that a later
// session's calls are logged like the first one's.
struct ZStreams {
    struct Entry {
        z_stream* zs = nullptr;
        bool deflating = false;
    };
    std::mutex lock;
    std::map<uint32_t, Entry> map;
    std::atomic<uint32_t> said{0};
    static void end(const Entry& e) {
        if (!e.zs) return;
        if (e.deflating) deflateEnd(e.zs);
        else inflateEnd(e.zs);
        delete e.zs;
    }
    // The host stream behind the identity `id` from now on. An identity is a
    // live block of the guest's heap, so no other stream has it. A stream the
    // guest initialised again without ending is not ended here, as zlib does
    // not end one: its state may by now be another z_stream's, copied there,
    // and it goes with the session.
    void put(uint32_t id, z_stream* zs, bool deflating) {
        std::lock_guard<std::mutex> held(lock);
        Entry& e = map[id];
        end(e);
        e = Entry{zs, deflating};
    }
    // Every stream the session left open, ended; the guest's z_streams they
    // stood beside go with its memory.
    unsigned clear() {
        std::lock_guard<std::mutex> held(lock);
        const unsigned n = static_cast<unsigned>(map.size());
        for (auto& [g, e] : map) end(e);
        map.clear();
        said.store(0, std::memory_order_relaxed);
        return n;
    }
};
ZStreams& zStreams() {
    static ZStreams z;
    return z;
}
std::vector<iconv_t>& iconvs() {
    static std::vector<iconv_t> v;
    return v;
}
std::vector<regex_t*>& regexes() {
    static std::vector<regex_t*> v;
    return v;
}

// ICU's regular expressions, which are the other regex engine an app of this
// era reaches for -- through RegexKitLite, whose NSString category compiles a
// pattern with uregex_open and walks it with uregex_find. A guest that carries
// a copy can depend on it for its whole first screen: an app that routes by URL
// opens every screen as a path matched against the patterns its app delegate
// registers at launch.
//
// Just enough of ICU's ABI to call it, declared here rather than included.
// What is wanted of <unicode/uregex.h> is four integers and one flat struct,
// and not one of them differs between a 32-bit guest and this host: a UChar is
// a UTF-16 code unit, a UErrorCode is an int32_t enum, a UBool is an int8_t,
// and a UParseError is two int32_ts followed by two sixteen-unit arrays with
// no pointer anywhere in it. The entry points are reached by name below, the
// way the host's SQLite and libiconv are, so the header would be carried for
// the typedefs alone.
using IcuChar = uint16_t;    // UChar
using IcuStatus = int32_t;   // UErrorCode
constexpr IcuStatus kIcuZeroError = 0;         // U_ZERO_ERROR
constexpr IcuStatus kIcuIllegalArgument = 1;   // U_ILLEGAL_ARGUMENT_ERROR
constexpr IcuStatus kIcuInternalError = 5;     // U_INTERNAL_PROGRAM_ERROR
constexpr IcuStatus kIcuBufferOverflow = 15;   // U_BUFFER_OVERFLOW_ERROR
constexpr IcuStatus kIcuStringNotTerminated = -124;  // U_STRING_NOT_TERMINATED_WARNING
// U_FAILURE, which is what every caller of these reads rather than the value.
bool icuFailure(IcuStatus s) { return s > kIcuZeroError; }
constexpr uint32_t kIcuParseContextLen = 16;   // U_PARSE_CONTEXT_LEN
constexpr uint32_t kIcuParseErrorSize = 4 + 4 + 2 * 2 * kIcuParseContextLen;

using IcuOpenFn = void* (*)(const IcuChar*, int32_t, uint32_t, void*, IcuStatus*);
using IcuCloseFn = void (*)(void*);
using IcuSetTextFn = void (*)(void*, const IcuChar*, int32_t, IcuStatus*);
using IcuFindFn = int8_t (*)(void*, int32_t, IcuStatus*);
using IcuFindNextFn = int8_t (*)(void*, IcuStatus*);
using IcuResetFn = void (*)(void*, int32_t, IcuStatus*);
using IcuIndexFn = int32_t (*)(void*, int32_t, IcuStatus*);  // start and end
using IcuGroupCountFn = int32_t (*)(void*, IcuStatus*);
using IcuReplaceFn = int32_t (*)(void*, const IcuChar*, int32_t, IcuChar**,
                                 int32_t*, IcuStatus*);
using IcuTailFn = int32_t (*)(void*, IcuChar**, int32_t*, IcuStatus*);
using IcuErrorNameFn = const char* (*)(IcuStatus);

// A compiled expression the guest opened, and the two strings ICU is left
// pointing into while it lives.
//
// The buffers are the whole reason this is a record rather than a pointer.
// uregex_setText says it in its own header -- "Regular expression matching
// operations work directly on the application's string data. No copy is made"
// -- so whatever is handed over has to stay put until the next setText or the
// close, which is long after the shim that made the call has returned. Copying
// the guest's bytes here and keeping them is what gives them that lifetime
// without this side having to trust a guest pointer to still be a string when
// ICU next reads it: a bridge runs with the guest fault handler down, and a
// buffer freed and unmapped under a regex that is still set to it would take
// the host with it rather than raising anything the guest could see.
//
// The pattern is kept on the same terms, and for a weaker reason honestly
// stated: uregex_open's documentation says nothing either way about the
// storage it is handed, where setText's says plainly that it keeps it. An
// undertaking that is not made is not one to rely on, and the copy costs one
// allocation per expression -- RegexKitLite caches a couple of dozen at most.
struct IcuRegex {
    void* re = nullptr;
    std::vector<IcuChar> pattern;
    std::vector<IcuChar> text;
};
std::vector<IcuRegex*>& icuRegexes() {
    static std::vector<IcuRegex*> v;
    return v;
}
IcuRegex* icuRegexFor(uint32_t handle) {
    const uint32_t i = handle - kIcuRegexBase;
    return i < icuRegexes().size() ? icuRegexes()[i] : nullptr;
}

// Reads the guest's outgoing argument list: r0-r3, then the stack.
class Args {
public:
    Args(CpuState& cpu, GuestMemory& memory) : cpu_(cpu), memory_(memory) {}

    uint32_t next() {
        if (core_ < 4) return cpu_.r[core_++];
        uint32_t v = memory_.read<uint32_t>(cpu_.sp() + stack_);
        stack_ += 4;
        return v;
    }
    // The word `next()` would return, and the ones after it, without consuming
    // any of them. For a call that has to look at its arguments before it
    // knows which of two answers it is giving -- sysctl reads its mib to find
    // out whether it is the route table -- and then wants to read them again
    // in order.
    uint32_t peek(unsigned ahead = 0) const {
        const unsigned at = core_ + ahead;
        if (at < 4) return cpu_.r[at];
        return memory_.read<uint32_t>(cpu_.sp() + stack_ + (at - 4) * 4);
    }
    // Two ordinary words, in the two places the next two words would go.
    // Generic AAPCS would round up to an even register and pad the stack to
    // eight, because there a 64-bit type is eight-byte aligned; iOS aligns it
    // to four, so nothing is skipped and a value that reaches the end of the
    // core registers is split between r3 and the stack. lseek is the plainest
    // witness: its callers sign-extend the offset into r2 from r1 and put the
    // whence in r3, which under the other rule would be the offset's high half.
    uint64_t next64() {
        uint64_t lo = next();
        return lo | (static_cast<uint64_t>(next()) << 32);
    }
    float nextf() {
        uint32_t bits = next();
        float f;
        memcpy(&f, &bits, 4);
        return f;
    }
    double nextd() {
        uint64_t bits = next64();
        double d;
        memcpy(&d, &bits, 8);
        return d;
    }

private:
    CpuState& cpu_;
    GuestMemory& memory_;
    uint32_t core_ = 0;
    uint32_t stack_ = 0;
};

// ---- libc++'s std::basic_string, at either width
//
// The layout case 166 describes for char, made generic over the character:
// twelve bytes by value, the low bit of the first byte saying long or short.
//
//   long:   cap+1|1 (4)  size (4)  data (4)        -- cap and size in characters
//   short:  size<<1 (1)  chars from offset 1        -- char:    ten and a NUL
//           size<<1 (1)  chars from offset 4        -- wchar_t: one and a NUL
//
// For wchar_t the short form's characters start at four because the union
// that holds the size byte is aligned to the character, and `__min_cap` is
// (12 - 1) / 4 = 2, so the short form holds one character and its terminator.
//
// Every method below reads the string out whole, does what the method does
// to it here, and writes it back -- which is what case 166's own char methods
// already do, and for the same reason: a pointer argument may point into the
// string being changed.
template <class T>
class GuestLibcxxString {
public:
    GuestLibcxxString(GuestMemory& memory, GuestHeap& heap) : memory_(memory), heap_(heap) {}
    using Text = std::basic_string<T>;
    static constexpr uint32_t kShortCap = sizeof(T) == 1 ? 10 : 1;
    static constexpr uint32_t kShortData = sizeof(T) == 1 ? 1 : 4;

    bool isLong(uint32_t p) const { return (memory_.read<uint8_t>(p) & 1) != 0; }
    uint32_t size(uint32_t p) const {
        return isLong(p) ? memory_.read<uint32_t>(p + 4) : (memory_.read<uint8_t>(p) >> 1);
    }
    uint32_t data(uint32_t p) const { return isLong(p) ? memory_.read<uint32_t>(p + 8) : p + kShortData; }
    uint32_t capacity(uint32_t p) const {
        return isLong(p) ? (memory_.read<uint32_t>(p) & ~1u) - 1 : kShortCap;
    }
    T at(uint32_t from, uint32_t i) const { return memory_.read<T>(from + i * sizeof(T)); }
    Text read(uint32_t from, uint32_t n) const {
        Text s;
        s.reserve(n);
        for (uint32_t i = 0; i < n; ++i) s.push_back(at(from, i));
        return s;
    }
    // A NUL-terminated run of the guest's characters, bounded.
    Text readTerminated(uint32_t from) const {
        Text s;
        while (from && s.size() < (1u << 24)) {
            const uint64_t end = memory_.regionEnd(from + static_cast<uint32_t>(s.size()) * sizeof(T));
            if (end < from + (s.size() + 1) * sizeof(T)) break;
            const T c = at(from, static_cast<uint32_t>(s.size()));
            if (!c) break;
            s.push_back(c);
        }
        return s;
    }
    Text whole(uint32_t p) const { return read(data(p), size(p)); }
    // A raw object becomes an empty short string.
    void initRaw(uint32_t p) {
        memory_.write<uint32_t>(p, 0);
        memory_.write<uint32_t>(p + 4, 0);
        memory_.write<uint32_t>(p + 8, 0);
    }
    // Grows to hold `want` characters, keeping what is there; short stays
    // short while it fits, because the guest's inlined reads depend on it.
    bool reserve(uint32_t p, uint32_t want) {
        if (want <= capacity(p)) return true;
        const uint32_t n = size(p);
        const uint32_t cap = ((want + 16) & ~15u) - 1;
        const uint32_t block = heap_.alloc((cap + 1) * sizeof(T));
        if (!block) return false;
        const uint32_t old = data(p);
        for (uint32_t i = 0; i <= n && i <= cap; ++i)
            memory_.write<T>(block + i * sizeof(T), at(old, i));
        if (isLong(p)) heap_.free(old);
        memory_.write<uint32_t>(p, (cap + 1) | 1u);
        memory_.write<uint32_t>(p + 4, n);
        memory_.write<uint32_t>(p + 8, block);
        return true;
    }
    void setSize(uint32_t p, uint32_t n) {
        if (isLong(p)) memory_.write<uint32_t>(p + 4, n);
        else memory_.write<uint8_t>(p, static_cast<uint8_t>(n << 1));
        memory_.write<T>(data(p) + n * sizeof(T), 0);
    }
    // More characters at the end, grown by __grow_by where there is no room --
    // to twice what there was, which is what keeps a string filled a character
    // at a time from being moved for each -- and put there without the rest
    // being read out. `more` is this side's own copy.
    bool append(uint32_t p, const Text& more) {
        const uint32_t was = size(p), cap = capacity(p), n = static_cast<uint32_t>(more.size());
        if (n > cap - was && !growBy(p, cap, was + n - cap, was, was, 0, n, nullptr)) return false;
        const uint32_t end = data(p) + was * sizeof(T);
        for (uint32_t i = 0; i < n; ++i) memory_.write<T>(end + i * sizeof(T), more[i]);
        setSize(p, was + n);
        return true;
    }
    bool write(uint32_t p, const Text& s) {
        if (!reserve(p, static_cast<uint32_t>(s.size()))) return false;
        const uint32_t dst = data(p);
        for (size_t i = 0; i < s.size(); ++i)
            memory_.write<T>(dst + static_cast<uint32_t>(i) * sizeof(T), s[i]);
        setSize(p, static_cast<uint32_t>(s.size()));
        return true;
    }
    // __grow_by(old_cap, delta_cap, old_sz, n_copy, n_del, n_add): a new
    // buffer of at least old_cap + delta_cap, the first n_copy characters
    // kept, n_del dropped after them, a gap of n_add left for the caller, and
    // the rest moved up behind it. The size is the caller's to set.
    bool growBy(uint32_t p, uint32_t old_cap, uint32_t delta, uint32_t old_sz, uint32_t n_copy,
                uint32_t n_del, uint32_t n_add, const Text* fill) {
        const uint32_t old = data(p);
        const uint32_t want = std::max(old_cap + delta, 2 * old_cap);
        const uint32_t cap = ((want + 16) & ~15u) - 1;
        const uint32_t block = heap_.alloc((cap + 1) * sizeof(T));
        if (!block) return false;
        for (uint32_t i = 0; i < n_copy; ++i) memory_.write<T>(block + i * sizeof(T), at(old, i));
        if (fill)
            for (uint32_t i = 0; i < n_add && i < fill->size(); ++i)
                memory_.write<T>(block + (n_copy + i) * sizeof(T), (*fill)[i]);
        const uint32_t rest = old_sz >= n_del + n_copy ? old_sz - n_del - n_copy : 0;
        for (uint32_t i = 0; i < rest; ++i)
            memory_.write<T>(block + (n_copy + n_add + i) * sizeof(T), at(old, n_copy + n_del + i));
        if (isLong(p)) heap_.free(old);
        memory_.write<uint32_t>(p, (cap + 1) | 1u);
        memory_.write<uint32_t>(p + 8, block);
        if (fill) {
            const uint32_t n = n_copy + n_add + rest;
            memory_.write<uint32_t>(p + 4, n);
            memory_.write<T>(block + n * sizeof(T), 0);
        } else {
            memory_.write<uint32_t>(p + 4, old_sz);
        }
        return true;
    }

private:
    GuestMemory& memory_;
    GuestHeap& heap_;
};

// The methods of one libc++ string class that case 166 does not spell out for
// char, and every one of them for wchar_t. `method` is the mangled name after
// the class -- "6appendEmc" -- with the character's letter, c or w, written
// as '%' in the table below, and `konst` whether it was the __ZNK spelling.
// Answers false, with nothing consumed, for a method this does not know.
template <class T>
bool libcxxStringMethod(const std::string& method, bool konst, Args& a, CpuState& cpu,
                        GuestMemory& memory, GuestHeap& heap, std::string* err) {
    GuestLibcxxString<T> S(memory, heap);
    using Text = typename GuestLibcxxString<T>::Text;
    const char letter = sizeof(T) == 1 ? 'c' : 'w';
    auto is = [&](const char* pattern, bool k = false) {
        if (k != konst) return false;
        std::string want(pattern);
        for (char& ch : want)
            if (ch == '%') ch = letter;
        return method == want;
    };
    constexpr uint32_t kNpos = 0xFFFFFFFFu;
    auto pos32 = [](size_t v) { return v == Text::npos ? kNpos : static_cast<uint32_t>(v); };
    auto posIn = [](uint32_t v) { return v == kNpos ? Text::npos : static_cast<size_t>(v); };
    auto out = [&](uint32_t v) { cpu.r[0] = v; return true; };
    auto fail = [&](const char* why) {
        if (err) *err = why;
        return false;
    };
    auto stored = [&](uint32_t self, const Text& s) {
        return S.write(self, s) ? out(self) : fail("no room in the guest heap for a std::string");
    };
    auto added = [&](uint32_t self, const Text& more) {
        return S.append(self, more) ? out(self) : fail("no room in the guest heap for a std::string");
    };

    // ---- the ones that change it
    if (is("6appendEm%")) {
        const uint32_t self = a.next(), n = a.next();
        return added(self, Text(n, static_cast<T>(a.next())));
    }
    if (is("6appendEPK%") || is("6appendEPK%m")) {
        const uint32_t self = a.next(), from = a.next();
        return added(self, method.back() == 'm' ? S.read(from, a.next()) : S.readTerminated(from));
    }
    if (is("6appendERKS5_") || is("6appendERKS5_mm")) {
        const uint32_t self = a.next(), other = a.next();
        const Text o = S.whole(other);
        if (method == "6appendERKS5_") return added(self, o);
        const uint32_t pos = a.next(), n = a.next();
        if (pos > o.size()) return fail("std::basic_string::append past the end");
        return added(self, o.substr(pos, posIn(n)));
    }
    if (is("9push_backE%")) {
        const uint32_t self = a.next();
        return S.append(self, Text(1, static_cast<T>(a.next()))) ||
               fail("no room in the guest heap for a std::string");
    }
    if (is("6resizeEm%")) {
        const uint32_t self = a.next(), n = a.next();
        Text s = S.whole(self);
        s.resize(n, static_cast<T>(a.next()));
        return S.write(self, s) || fail("no room in the guest heap for a std::string");
    }
    if (is("7reserveEm")) {
        const uint32_t self = a.next(), n = a.next();
        return S.reserve(self, n) || fail("no room in the guest heap for a std::string");
    }
    if (is("6assignEPK%") || is("6assignEPK%m")) {
        const uint32_t self = a.next(), from = a.next();
        return stored(self, method.back() == 'm' ? S.read(from, a.next()) : S.readTerminated(from));
    }
    if (is("6assignEm%")) {
        const uint32_t self = a.next(), n = a.next();
        return stored(self, Text(n, static_cast<T>(a.next())));
    }
    if (is("6assignERKS5_mm")) {
        const uint32_t self = a.next(), other = a.next(), pos = a.next(), n = a.next();
        const Text o = S.whole(other);
        if (pos > o.size()) return fail("std::basic_string::assign past the end");
        return stored(self, o.substr(pos, posIn(n)));
    }
    if (is("aSERKS5_")) {
        const uint32_t self = a.next(), other = a.next();
        return self == other ? out(self) : stored(self, S.whole(other));
    }
    if (is("aSE%")) {
        const uint32_t self = a.next();
        return stored(self, Text(1, static_cast<T>(a.next())));
    }
    if (is("aSEPK%")) {
        const uint32_t self = a.next(), from = a.next();
        return stored(self, S.readTerminated(from));
    }
    if (is("5eraseEmm")) {
        const uint32_t self = a.next(), pos = a.next(), n = a.next();
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::erase past the end");
        s.erase(pos, posIn(n));
        return stored(self, s);
    }
    if (is("6insertEmPK%") || is("6insertEmPK%m")) {
        const uint32_t self = a.next(), pos = a.next(), from = a.next();
        Text s = S.whole(self);
        const Text add = method.back() == 'm' ? S.read(from, a.next()) : S.readTerminated(from);
        if (pos > s.size()) return fail("std::basic_string::insert past the end");
        s.insert(pos, add);
        return stored(self, s);
    }
    if (is("6insertEmm%")) {
        const uint32_t self = a.next(), pos = a.next(), n = a.next();
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::insert past the end");
        s.insert(pos, n, static_cast<T>(a.next()));
        return stored(self, s);
    }
    // insert(const_iterator, c): the iterator is an address in the string's
    // own buffer, and what comes back is the address of the new character --
    // in the buffer as it is after the insert, which may have moved.
    if (is("6insertENS_11__wrap_iterIPK%EE%")) {
        const uint32_t self = a.next(), it = a.next();
        const T c = static_cast<T>(a.next());
        Text s = S.whole(self);
        const uint32_t base = S.data(self);
        const uint32_t pos = it >= base ? (it - base) / sizeof(T) : 0;
        if (pos > s.size()) return fail("std::basic_string::insert at an iterator not its own");
        s.insert(s.begin() + pos, c);
        if (!S.write(self, s)) return fail("no room in the guest heap for a std::string");
        return out(S.data(self) + pos * sizeof(T));
    }
    if (is("7replaceEmmPK%") || is("7replaceEmmPK%m")) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), from = a.next();
        const Text with = method.back() == 'm' ? S.read(from, a.next()) : S.readTerminated(from);
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::replace past the end");
        s.replace(pos, posIn(n1), with);
        return stored(self, s);
    }
    if (is("7replaceEmmRKS5_mm")) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), other = a.next();
        const uint32_t pos2 = a.next(), n2 = a.next();
        const Text o = S.whole(other);
        Text s = S.whole(self);
        if (pos > s.size() || pos2 > o.size()) return fail("std::basic_string::replace past the end");
        s.replace(pos, posIn(n1), o.substr(pos2, posIn(n2)));
        return stored(self, s);
    }
    if (is("7replaceEmmm%")) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), n2 = a.next();
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::replace past the end");
        s.replace(pos, posIn(n1), n2, static_cast<T>(a.next()));
        return stored(self, s);
    }
    if (is("9__grow_byEmmmmmm") || is("21__grow_by_and_replaceEmmmmmmPK%")) {
        const uint32_t self = a.next(), old_cap = a.next(), delta = a.next(), old_sz = a.next();
        const uint32_t n_copy = a.next(), n_del = a.next(), n_add = a.next();
        Text fill;
        const bool replacing = method[0] == '2';
        if (replacing) fill = S.read(a.next(), n_add);
        return S.growBy(self, old_cap, delta, old_sz, n_copy, n_del, n_add, replacing ? &fill : nullptr) ||
               fail("no room in the guest heap for a std::string");
    }
    // ---- construction and destruction
    if (is("6__initEPK%m") || is("6__initEPK%mm")) {
        const uint32_t self = a.next(), from = a.next(), n = a.next();
        const bool hinted = method == std::string("6__initEPK") + letter + "mm";
        const uint32_t want = hinted ? a.next() : n;
        const Text s = S.read(from, n);
        S.initRaw(self);
        if (!S.reserve(self, std::max(want, n))) return fail("no room in the guest heap for a std::string");
        return stored(self, s);
    }
    if (is("6__initEm%")) {
        const uint32_t self = a.next(), n = a.next();
        const T c = static_cast<T>(a.next());
        S.initRaw(self);
        return stored(self, Text(n, c));
    }
    if (is("C1ERKS5_") || is("C2ERKS5_")) {
        const uint32_t self = a.next(), other = a.next();
        const Text s = S.whole(other);
        S.initRaw(self);
        return stored(self, s);
    }
    if (is("C1ERKS5_mmRKS4_") || is("C2ERKS5_mmRKS4_")) {
        const uint32_t self = a.next(), other = a.next(), pos = a.next(), n = a.next();
        const Text o = S.whole(other);
        if (pos > o.size()) return fail("std::basic_string substring starts past the end");
        S.initRaw(self);
        return stored(self, o.substr(pos, posIn(n)));
    }
    if (is("D1Ev") || is("D2Ev")) {
        const uint32_t self = a.next();
        if (S.isLong(self)) heap.free(S.data(self));
        memory.write<uint8_t>(self, 0);
        return true;
    }
    // ---- the ones that only look
    auto findish = [&](const char* name, auto op) -> int {
        std::string with_s = std::string(name) + "EPK%mm", with_c = std::string(name) + "E%m";
        if (is(with_s.c_str(), true)) {
            const uint32_t self = a.next(), from = a.next(), pos = a.next(), n = a.next();
            return out(pos32(op(S.whole(self), S.read(from, n), posIn(pos)))) ? 1 : 0;
        }
        if (is(with_c.c_str(), true)) {
            const uint32_t self = a.next();
            const T c = static_cast<T>(a.next());
            const uint32_t pos = a.next();
            return out(pos32(op(S.whole(self), Text(1, c), posIn(pos)))) ? 1 : 0;
        }
        return -1;
    };
    int got;
    if ((got = findish("4find", [](const Text& s, const Text& t, size_t p) { return s.find(t, p); })) >= 0) return got;
    if ((got = findish("5rfind", [](const Text& s, const Text& t, size_t p) { return s.rfind(t, p); })) >= 0) return got;
    if ((got = findish("13find_first_of", [](const Text& s, const Text& t, size_t p) { return s.find_first_of(t, p); })) >= 0) return got;
    if ((got = findish("12find_last_of", [](const Text& s, const Text& t, size_t p) { return s.find_last_of(t, p); })) >= 0) return got;
    if ((got = findish("17find_first_not_of", [](const Text& s, const Text& t, size_t p) { return s.find_first_not_of(t, p); })) >= 0) return got;
    if ((got = findish("16find_last_not_of", [](const Text& s, const Text& t, size_t p) { return s.find_last_not_of(t, p); })) >= 0) return got;
    auto sign = [](int c) { return static_cast<uint32_t>(c < 0 ? -1 : c > 0 ? 1 : 0); };
    if (is("7compareEPK%", true)) {
        const uint32_t self = a.next(), from = a.next();
        return out(sign(S.whole(self).compare(S.readTerminated(from))));
    }
    if (is("7compareERKS5_", true)) {
        const uint32_t self = a.next(), other = a.next();
        return out(sign(S.whole(self).compare(S.whole(other))));
    }
    if (is("7compareEmmPK%", true) || is("7compareEmmPK%m", true)) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), from = a.next();
        const Text t = method.back() == 'm' ? S.read(from, a.next()) : S.readTerminated(from);
        const Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::compare past the end");
        return out(sign(s.compare(pos, posIn(n1), t)));
    }
    if (is("7compareEmmRKS5_mm", true) || is("7compareEmmRKS5_", true)) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), other = a.next();
        const Text o = S.whole(other), s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::compare past the end");
        if (method.back() == '_') return out(sign(s.compare(pos, posIn(n1), o)));
        const uint32_t pos2 = a.next(), n2 = a.next();
        if (pos2 > o.size()) return fail("std::basic_string::compare past the end");
        return out(sign(s.compare(pos, posIn(n1), o, pos2, posIn(n2))));
    }
    // copy(dst, n, pos): at most n characters from pos, not terminated, and
    // how many there were.
    if (is("4copyEP%mm", true)) {
        const uint32_t self = a.next(), dst = a.next(), n = a.next(), pos = a.next();
        const Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::copy past the end");
        const Text part = s.substr(pos, posIn(n));
        if (!part.empty() && memory.regionEnd(dst) < dst + part.size() * sizeof(T))
            return fail("std::basic_string::copy into memory that is not there");
        for (size_t i = 0; i < part.size(); ++i)
            memory.write<T>(dst + static_cast<uint32_t>(i) * sizeof(T), part[i]);
        return out(static_cast<uint32_t>(part.size()));
    }
    if (is("2atEm", true) || is("2atEm")) {
        const uint32_t self = a.next(), pos = a.next();
        if (pos >= S.size(self)) return fail("std::basic_string::at past the end");
        return out(S.data(self) + pos * sizeof(T));
    }
    return false;
}
