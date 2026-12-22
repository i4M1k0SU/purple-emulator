// Part of core/src/bridge/libc_bridge.mm: LibcBridge::wideIostream(), libstdc++'s wide iostreams: the strings and the stream operations.
// ---- libstdc++'s wide iostreams, in the guest's own memory
//
// Eight apps of the 1,346 build wide string streams inline, and an inlined
// constructor is the guest laying the object out itself: ios_base's
// constructor, the vptrs out of the VTT, basic_streambuf's fields, _M_string,
// _M_stringbuf_init, basic_ios::init. So what it hands this side afterwards is
// a real libstdc++ object, and the only model that can answer for it is
// libstdc++'s own: the characters live in the stringbuf's _M_string and the six
// buffer pointers point into them, and the guest's inlined sputc and sgetc walk
// those pointers without asking.
//
// That is the whole design. Nothing is kept on this side for a string stream
// -- not even for the ones this side constructs, which are built exactly as an
// inlined constructor builds them -- and every operation is <sstream.tcc>'s
// algorithm over guest memory with four-byte characters. A virtual reached
// through one of this side's three vtables (streambuf, stringbuf, filebuf) is
// answered in place; one the guest overrode is entered through its pointer.
//
// The layouts are the narrow ones with the character widened where a member
// is a character: basic_streambuf is the same 32 bytes, basic_stringbuf the
// same 40, and basic_ios is 140 rather than 136 because _M_fill is a wchar_t
// -- so _M_fill_init is at 120, _M_streambuf at 124 and the three cached facets
// after it. A string stream's subobjects sit where the narrow ones do: an
// ostringstream's basic_ios at 44, an istringstream's at 48, a stringstream's
// at 52 with its ostream eight bytes in. The wstringstream probe in the suite
// reads basic_ios's state at 52 + 20 and always has.
//
// A wide file stream reads and writes through a host FILE*, one byte per
// character each way, which is what codecvt<wchar_t, char> does in the C
// locale of the phone: a byte is the wchar_t of the same value, and a wchar_t
// past 0xFF has no byte and fails the write.
bool LibcBridge::wideIostream(const std::string& sym, Interpreter& interpreter,
                              ObjCBridge& objc, std::string* err, bool* ok) {
    *ok = true;
    if (sym.compare(0, 3, "__Z") != 0) return false;
    // basic_string<wchar_t> carries the same traits in its name and is
    // answered by libstdcxxStringMethod; nothing here is a string's member.
    if (sym.compare(0, 8, "__ZNSbIw") == 0 || sym.compare(0, 9, "__ZNKSbIw") == 0) return false;
    const bool family = sym.find("IwSt11char_traitsIwE") != std::string::npos ||
                        sym.find("8numpunctIwE") != std::string::npos;
    if (!family) return false;

    GuestMemory& memory = *heap_.memory();
    CpuState& cpu = interpreter.cpu();
    Args a(cpu, memory);
    const Loader& loader = interpreter.loaderRef();

    // ---- the fields
    constexpr uint32_t kEback = 4, kGptr = 8, kEgptr = 12, kPbase = 16, kPptr = 20, kEpptr = 24;
    constexpr uint32_t kSbSize = 32, kMode = 32, kStr = 36, kStrbSize = 40;
    constexpr uint32_t kPrec = 4, kWidth = 8, kFlags = 12, kExcept = 16, kState = 20;
    constexpr uint32_t kIosLoc = 108, kTie = 112, kFill = 116, kFillInit = 120, kRdbuf = 124;
    constexpr uint32_t kCtype = 128, kWIosSize = 140;
    constexpr uint32_t kGcount = 4;
    // The slots, from the address point, in basic_streambuf's order.
    constexpr uint32_t kSImbue = 2, kSSetbuf = 3, kSSeekoff = 4, kSSeekpos = 5, kSSync = 6;
    constexpr uint32_t kSShowmanyc = 7, kSXsgetn = 8, kSUnderflow = 9, kSUflow = 10;
    constexpr uint32_t kSPbackfail = 11, kSXsputn = 12, kSOverflow = 13;
    // <bits/ios_base.h>'s flags.
    constexpr uint32_t kBoolalpha = 0x1, kFixed = 0x4, kInternal = 0x10;
    constexpr uint32_t kScientific = 0x100, kShowpoint = 0x400, kShowpos = 0x800;
    constexpr uint32_t kUnitbuf = 0x2000, kRight = 0x80;
    // A wifstream's buffer, read a run at a time.
    constexpr uint32_t kFileChunk = 1024;

    // ---- the classes, by the mangled name each member is spelled under
    static const std::string kSB = "St15basic_streambufIwSt11char_traitsIwEE";
    static const std::string kSTRB = "St15basic_stringbufIwSt11char_traitsIwESaIwEE";
    static const std::string kFB = "St13basic_filebufIwSt11char_traitsIwEE";
    static const std::string kIOS = "St9basic_iosIwSt11char_traitsIwEE";
    static const std::string kIS = "St13basic_istreamIwSt11char_traitsIwEE";
    static const std::string kOS = "St13basic_ostreamIwSt11char_traitsIwEE";
    static const std::string kIOST = "St14basic_iostreamIwSt11char_traitsIwEE";
    static const std::string kISS = "St19basic_istringstreamIwSt11char_traitsIwESaIwEE";
    static const std::string kOSS = "St19basic_ostringstreamIwSt11char_traitsIwESaIwEE";
    static const std::string kSS = "St18basic_stringstreamIwSt11char_traitsIwESaIwEE";
    static const std::string kIFS = "St14basic_ifstreamIwSt11char_traitsIwEE";
    static const std::string kOFS = "St14basic_ofstreamIwSt11char_traitsIwEE";
    static const std::string kFS = "St13basic_fstreamIwSt11char_traitsIwEE";
    enum Cls { kClsSB, kClsSTRB, kClsFB, kClsIOS, kClsIS, kClsOS, kClsIOST, kClsISS, kClsOSS,
               kClsSS, kClsIFS, kClsOFS, kClsFS, kClsNone };
    static const std::string* const kNames[] = {&kSB, &kSTRB, &kFB, &kIOS, &kIS, &kOS, &kIOST,
                                                &kISS, &kOSS, &kSS, &kIFS, &kOFS, &kFS};
    // __ZN<class><member>, __ZNK<class><member>, and the two thunk spellings.
    int cls = kClsNone, thunk = 0;
    std::string m;
    {
        size_t at = 0;
        if (sym.compare(0, 12, "__ZTv0_n12_N") == 0) { thunk = 1; at = 12; }
        else if (sym.compare(0, 9, "__ZThn8_N") == 0) { thunk = 2; at = 9; }
        else if (sym.compare(0, 5, "__ZNK") == 0) at = 5;
        else if (sym.compare(0, 4, "__ZN") == 0) at = 4;
        for (int i = 0; at && i < kClsNone; ++i) {
            if (sym.compare(at, kNames[i]->size(), *kNames[i]) == 0) {
                cls = i;
                m = sym.substr(at + kNames[i]->size());
                break;
            }
        }
    }

    // ---- guest memory, refused where it is not there or not writable
    auto fits = [&](uint32_t at, uint64_t n) {
        return at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + n;
    };
    auto rd = [&](uint32_t at) -> uint32_t { return fits(at, 4) ? memory.read<uint32_t>(at) : 0; };
    auto rd8 = [&](uint32_t at) -> uint32_t { return fits(at, 1) ? memory.read<uint8_t>(at) : 0; };
    auto wr = [&](uint32_t at, uint32_t v) {
        if (fits(at, 4) && memory.isWritable(at) && memory.isWritable(at + 3)) memory.write<uint32_t>(at, v);
    };
    auto wr8 = [&](uint32_t at, uint32_t v) {
        if (fits(at, 1) && memory.isWritable(at)) memory.write<uint8_t>(at, static_cast<uint8_t>(v));
    };
    auto zero = [&](uint32_t at, uint32_t n) {
        if (fits(at, n) && memory.isWritable(at) && memory.isWritable(at + n - 1)) memset(memory.host(at), 0, n);
    };
    auto refuse = [&](const std::string& what) {
        *ok = false;
        if (err) *err = what;
        return true;
    };
    auto vbase = [&](uint32_t obj) -> int32_t {
        const uint32_t vp = rd(obj);
        return vp >= 12 ? static_cast<int32_t>(rd(vp - 12)) : 0;
    };
    auto iosOf = [&](uint32_t obj) -> uint32_t {
        return obj ? obj + static_cast<uint32_t>(vbase(obj)) : 0;
    };
    auto setstate = [&](uint32_t ios, uint32_t bits) {
        if (ios) wr(ios + kState, rd(ios + kState) | bits);
    };
    auto table = [&](const std::string& key) { return iostreamTable(key, loader, objc); };
    const uint32_t vt_sb = table("__ZTV" + kSB);
    const uint32_t vt_strb = table("__ZTV" + kSTRB);
    const uint32_t vt_fb = table("__ZTV" + kFB);
    if (!vt_sb || !vt_strb || !vt_fb) return refuse("out of guest heap building the wide iostreams' tables");

    // ---- wstring representations: length, capacity and a reference count
    // twelve bytes in front of the characters, as basic_string<wchar_t>'s _Rep.
    auto repLen = [&](uint32_t data) { return data >= 12 ? rd(data - 12) : 0u; };
    auto repCap = [&](uint32_t data) { return data >= 12 ? rd(data - 8) : 0u; };
    auto chars = [&](uint32_t from, uint32_t n) {
        std::vector<uint32_t> v;
        if (n && n < (1u << 26) && fits(from, 4ull * n)) {
            v.resize(n);
            memcpy(v.data(), memory.host(from), 4ull * n);
        }
        return v;
    };
    // A representation of this side's: never the shared empty one, so that
    // the guest's inlined destructor, which compares against that one and
    // otherwise counts down and calls _M_destroy, frees exactly this block.
    auto newRep = [&](const uint32_t* text, uint32_t n, uint32_t cap) -> uint32_t {
        if (cap < n) cap = n;
        if (cap < 1) cap = 1;
        if (cap >= (1u << 26)) return 0;
        const uint32_t rep = heap_.alloc(12 + 4 * (cap + 1));
        if (!rep) return 0;
        memory.write<uint32_t>(rep, n);
        memory.write<uint32_t>(rep + 4, cap);
        memory.write<uint32_t>(rep + 8, 0);
        if (n) memcpy(memory.host(rep + 12), text, 4ull * n);
        memory.write<uint32_t>(rep + 12 + 4 * n, 0);
        return rep + 12;
    };
    // One owner fewer. The shared empty representation has no capacity and is
    // never freed; any other goes when its last owner does.
    auto dropRep = [&](uint32_t data) {
        if (data < 12 || !fits(data - 12, 12)) return;
        const uint32_t rep = data - 12;
        if (rd(rep + 4) == 0) return;
        const int32_t refs = static_cast<int32_t>(rd(rep + 8));
        if (refs > 0) wr(rep + 8, static_cast<uint32_t>(refs - 1));
        else heap_.free(rep);
    };
    auto wstrOf = [&](uint32_t s) {
        const uint32_t data = rd(s);
        return chars(data, repLen(data));
    };
    // A wstring returned by value: the caller's room gets a representation.
    auto giveWstr = [&](uint32_t out, const std::vector<uint32_t>& v) -> bool {
        const uint32_t d = newRep(v.data(), static_cast<uint32_t>(v.size()),
                                  static_cast<uint32_t>(v.size()));
        if (!d || !fits(out, 4)) return false;
        memory.write<uint32_t>(out, d);
        return true;
    };
    // And one assigned: the object's old representation given up.
    auto setWstr = [&](uint32_t s, const std::vector<uint32_t>& v) -> bool {
        const uint32_t d = newRep(v.data(), static_cast<uint32_t>(v.size()),
                                  static_cast<uint32_t>(v.size()));
        if (!d) return false;
        const uint32_t old = rd(s);
        wr(s, d);
        dropRep(old);
        return true;
    };
    auto widen = [](const std::string& s) {
        std::vector<uint32_t> v;
        v.reserve(s.size());
        for (unsigned char c : s) v.push_back(c);
        return v;
    };
    auto cspace = [](uint32_t c) {
        return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
    };

    // ---- basic_stringbuf<wchar_t>, after <sstream.tcc>
    auto sbmode = [&](uint32_t sb) { return rd(sb + kMode); };
    auto msync = [&](uint32_t sb, uint32_t base, uint32_t i, uint32_t o) {
        const uint32_t mode = sbmode(sb);
        const uint32_t data = rd(sb + kStr);
        uint32_t endg = base + 4 * repLen(data);
        uint32_t endp = base + 4 * repCap(data);
        if (base != data) {
            // setbuf: `i` is the size of the guest's array, and _M_string is
            // empty, so the get area is that array and the put area ends there.
            endg += 4 * i;
            i = 0;
            endp = endg;
        }
        if (mode & kModeIn) {
            wr(sb + kEback, base);
            wr(sb + kGptr, base + 4 * i);
            wr(sb + kEgptr, endg);
        }
        if (mode & kModeOut) {
            wr(sb + kPbase, base);
            wr(sb + kPptr, base + 4 * o);
            wr(sb + kEpptr, endp);
            if (!(mode & kModeIn)) {
                wr(sb + kEback, endg);
                wr(sb + kGptr, endg);
                wr(sb + kEgptr, endg);
            }
        }
    };
    // egptr() follows what has been written, which is how a stringstream
    // reads back its own insertions.
    auto updateEgptr = [&](uint32_t sb) {
        const uint32_t p = rd(sb + kPptr);
        if (p && p > rd(sb + kEgptr)) {
            if (sbmode(sb) & kModeIn) {
                wr(sb + kEgptr, p);
            } else {
                wr(sb + kEback, p);
                wr(sb + kGptr, p);
                wr(sb + kEgptr, p);
            }
        }
    };
    auto sbinit = [&](uint32_t sb, uint32_t mode) {
        wr(sb + kMode, mode);
        const uint32_t data = rd(sb + kStr);
        msync(sb, data, 0, (mode & (kModeAte | kModeApp)) ? repLen(data) : 0);
    };
    auto sbtext = [&](uint32_t sb) {
        const uint32_t pb = rd(sb + kPbase), pp = rd(sb + kPptr), eg = rd(sb + kEgptr);
        if (pp) {
            const uint32_t end = pp > eg ? pp : eg;
            return chars(pb, end > pb ? (end - pb) / 4 : 0);
        }
        return wstrOf(sb + kStr);
    };
    // basic_streambuf's constructor: this side's vtable, six null pointers,
    // and the locale word, which is zero for the classic locale here as it is
    // everywhere else this file reads one.
    auto makeBase = [&](uint32_t sb) {
        zero(sb, kSbSize);
        wr(sb, vt_sb + 8);
    };
    auto makeStringbuf = [&](uint32_t sb, uint32_t mode, const std::vector<uint32_t>& text) -> bool {
        if (!fits(sb, kStrbSize)) return false;
        makeBase(sb);
        const uint32_t d = newRep(text.data(), static_cast<uint32_t>(text.size()),
                                  static_cast<uint32_t>(text.size()));
        if (!d) return false;
        wr(sb + kStr, d);
        wr(sb, vt_strb + 8);
        sbinit(sb, mode);
        return true;
    };
    // ~basic_stringbuf, which leaves the base's vptr behind as the real one does.
    auto unmakeStringbuf = [&](uint32_t sb) {
        dropRep(rd(sb + kStr));
        wr(sb + kStr, 0);
        wr(sb, vt_sb + 8);
    };
    auto strOverflow = [&](uint32_t sb, uint32_t c) -> uint32_t {
        if (!(sbmode(sb) & kModeOut)) return kEof;
        if (c == kEof) return 0;  // not_eof
        const uint32_t pp = rd(sb + kPptr), ep = rd(sb + kEpptr);
        if (pp && pp < ep) {
            wr(pp, c);
            wr(sb + kPptr, pp + 4);
            return c;
        }
        // Full: a string of twice the capacity, or 512 characters, holding
        // what was written and the new character, and the pointers moved
        // across to it.
        const uint32_t data = rd(sb + kStr);
        const uint32_t pb = rd(sb + kPbase);
        std::vector<uint32_t> keep = pb ? chars(pb, ep > pb ? (ep - pb) / 4 : 0)
                                        : std::vector<uint32_t>();
        keep.push_back(c);
        const uint32_t gi = rd(sb + kGptr) > rd(sb + kEback) ? (rd(sb + kGptr) - rd(sb + kEback)) / 4 : 0;
        const uint32_t po = pb && pp > pb ? (pp - pb) / 4 : 0;
        const uint32_t nd = newRep(keep.data(), static_cast<uint32_t>(keep.size()),
                                   std::max<uint32_t>(2 * repCap(data), 512));
        if (!nd) return kEof;
        wr(sb + kStr, nd);
        dropRep(data);
        msync(sb, nd, gi, po);
        wr(sb + kPptr, rd(sb + kPptr) + 4);
        return c;
    };
    auto strUnderflow = [&](uint32_t sb) -> uint32_t {
        if (!(sbmode(sb) & kModeIn)) return kEof;
        updateEgptr(sb);
        const uint32_t g = rd(sb + kGptr);
        return g < rd(sb + kEgptr) ? rd(g) : kEof;
    };
    auto strPbackfail = [&](uint32_t sb, uint32_t c) -> uint32_t {
        const uint32_t eb = rd(sb + kEback), g = rd(sb + kGptr);
        if (!(eb < g)) return kEof;
        if (c == kEof) {
            wr(sb + kGptr, g - 4);
            return 0;
        }
        const bool same = rd(g - 4) == c;
        if (same || (sbmode(sb) & kModeOut)) {
            wr(sb + kGptr, g - 4);
            if (!same) wr(g - 4, c);
            return c;
        }
        return kEof;
    };
    auto strShowmanyc = [&](uint32_t sb) -> uint32_t {
        if (!(sbmode(sb) & kModeIn)) return kEof;
        updateEgptr(sb);
        const uint32_t g = rd(sb + kGptr), e = rd(sb + kEgptr);
        return e > g ? (e - g) / 4 : 0;
    };
    auto strSetbuf = [&](uint32_t sb, uint32_t s, int32_t n) -> uint32_t {
        if (s && n >= 0) {
            setWstr(sb + kStr, {});
            msync(sb, s, static_cast<uint32_t>(n), 0);
        }
        return sb;
    };
    // The two seeks answer an fpos: the offset, and a Darwin mbstate_t this
    // side leaves zero. Sixteen bytes are written, as the narrow seeks write
    // what they write -- the offset and the state's first word, which is all
    // any caller reads.
    auto putPos = [&](uint32_t out, int64_t off) {
        if (!fits(out, 16)) return;
        memory.write<uint64_t>(out, static_cast<uint64_t>(off));
        memory.write<uint64_t>(out + 8, 0);
    };
    auto strSeekoff = [&](uint32_t sb, int64_t off, uint32_t way, uint32_t which) -> int64_t {
        int64_t ret = -1;
        const uint32_t mode = sbmode(sb);
        bool in = (kModeIn & mode & which) != 0, out = (kModeOut & mode & which) != 0;
        const bool both = in && out && way != 1;
        in &= !(which & kModeOut);
        out &= !(which & kModeIn);
        const uint32_t beg = in ? rd(sb + kEback) : rd(sb + kPbase);
        if ((beg || !off) && (in || out || both)) {
            updateEgptr(sb);
            int64_t ni = off, no = off;
            if (way == 1) {
                ni += (static_cast<int64_t>(rd(sb + kGptr)) - beg) / 4;
                no += (static_cast<int64_t>(rd(sb + kPptr)) - beg) / 4;
            } else if (way == 2) {
                ni += (static_cast<int64_t>(rd(sb + kEgptr)) - beg) / 4;
                no = ni;
            }
            const int64_t span = (static_cast<int64_t>(rd(sb + kEgptr)) - beg) / 4;
            if ((in || both) && ni >= 0 && span >= ni) {
                wr(sb + kGptr, beg + 4 * static_cast<uint32_t>(ni));
                ret = ni;
            }
            if ((out || both) && no >= 0 && span >= no) {
                wr(sb + kPptr, beg + 4 * static_cast<uint32_t>(no));
                ret = no;
            }
        }
        return ret;
    };
    auto strSeekpos = [&](uint32_t sb, int64_t pos, uint32_t which) -> int64_t {
        const uint32_t mode = sbmode(sb);
        const bool in = (kModeIn & mode & which) != 0, out = (kModeOut & mode & which) != 0;
        const uint32_t beg = in ? rd(sb + kEback) : rd(sb + kPbase);
        if ((beg || !pos) && (in || out)) {
            updateEgptr(sb);
            if (pos >= 0 && pos <= (static_cast<int64_t>(rd(sb + kEgptr)) - beg) / 4) {
                if (in) wr(sb + kGptr, beg + 4 * static_cast<uint32_t>(pos));
                if (out) wr(sb + kPptr, beg + 4 * static_cast<uint32_t>(pos));
                return pos;
            }
        }
        return -1;
    };

    // ---- basic_filebuf<wchar_t>, over a host FILE*
    //
    // The get area is a run of the file read into a guest buffer of this
    // side's, one character per byte, so the guest's inlined sgetc reads it
    // without a trap; the put area stays null and every character goes out
    // through overflow, which is a write of one byte.
    auto fileOf = [&](uint32_t fb) -> WideFile* {
        auto it = wide_files_.find(fb);
        return it == wide_files_.end() ? nullptr : &it->second;
    };
    auto fileClose = [&](uint32_t fb) -> bool {
        auto it = wide_files_.find(fb);
        if (it == wide_files_.end()) return false;
        bool closed = true;
        if (it->second.f) closed = ::fclose(it->second.f) == 0;
        if (it->second.buf) heap_.free(it->second.buf);
        wide_files_.erase(it);
        wr(fb + kEback, 0);
        wr(fb + kGptr, 0);
        wr(fb + kEgptr, 0);
        return closed;
    };
    auto fileMode = [](uint32_t mode) -> const char* {
        const bool in = (mode & kModeIn) != 0, out = (mode & kModeOut) != 0;
        const bool trunc = (mode & kModeTrunc) != 0, app = (mode & kModeApp) != 0;
        if (app) return "ab";
        if (in && out) return trunc ? "w+b" : "r+b";
        if (out) return "wb";
        return "rb";
    };
    auto fileOpen = [&](uint32_t fb, const std::string& path, uint32_t mode) -> bool {
        if (fileOf(fb)) return false;  // already open: libstdc++'s open fails
        FILE* f = path.empty() ? nullptr : ::fopen(path.c_str(), fileMode(mode));
        if (!f) return false;
        if (mode & kModeAte) ::fseek(f, 0, SEEK_END);
        WideFile& wf = wide_files_[fb];
        wf = WideFile{};
        wf.f = f;
        wf.mode = mode;
        return true;
    };
    auto fileUnderflow = [&](uint32_t fb) -> uint32_t {
        const uint32_t g = rd(fb + kGptr);
        if (g && g < rd(fb + kEgptr)) return rd(g);
        WideFile* wf = fileOf(fb);
        if (!wf || !wf->f || !(wf->mode & kModeIn)) return kEof;
        if (!wf->buf) wf->buf = heap_.alloc(4 * kFileChunk);
        if (!wf->buf) return kEof;
        unsigned char run[kFileChunk];
        const size_t n = ::fread(run, 1, sizeof run, wf->f);
        for (size_t i = 0; i < n; ++i) memory.write<uint32_t>(wf->buf + 4 * static_cast<uint32_t>(i), run[i]);
        wr(fb + kEback, wf->buf);
        wr(fb + kGptr, wf->buf);
        wr(fb + kEgptr, wf->buf + 4 * static_cast<uint32_t>(n));
        return n ? rd(wf->buf) : kEof;
    };
    auto fileOverflow = [&](uint32_t fb, uint32_t c) -> uint32_t {
        WideFile* wf = fileOf(fb);
        if (!wf || !wf->f || !(wf->mode & kModeOut)) return kEof;
        if (c == kEof) return 0;
        // The C locale's wcrtomb: a character past a byte has no encoding.
        if (c > 0xFF) return kEof;
        return ::fputc(static_cast<int>(c), wf->f) == EOF ? kEof : c;
    };
    // Where the next character to be read is, in the file: the stream's
    // position less what is still in the get area.
    auto fileSeek = [&](uint32_t fb, int64_t off, int whence) -> int64_t {
        WideFile* wf = fileOf(fb);
        if (!wf || !wf->f) return -1;
        if (whence == SEEK_CUR) {
            const uint32_t g = rd(fb + kGptr), e = rd(fb + kEgptr);
            off -= e > g ? (e - g) / 4 : 0;
        }
        wr(fb + kEback, wf->buf);
        wr(fb + kGptr, wf->buf);
        wr(fb + kEgptr, wf->buf);
        if (::fseeko(wf->f, off, whence) != 0) return -1;
        return ::ftello(wf->f);
    };

    // ---- the three standard wide streams' buffer: characters to the log a
    // line at a time, as the narrow ones go.
    auto stdIndex = [&](uint32_t sb) -> int {
        for (int i = 0; i < 3; ++i)
            if (sb && sb == wide_std_bufs_[i]) return i;
        return -1;
    };
    auto stdPut = [&](int which, uint32_t c) {
        std::string& line = wide_std_line_[which];
        if (c == '\n') {
            static const char* const kStd[3] = {"wcout", "wcerr", "wclog"};
            if (++std_stream_lines_ <= 2000)
                NSLog(@"ios32: guest %s: %s", kStd[which], line.c_str());
            line.clear();
            return;
        }
        if (c < 0x80) {
            line.push_back(static_cast<char>(c));
        } else if (c < 0x800) {
            line.push_back(static_cast<char>(0xC0 | (c >> 6)));
            line.push_back(static_cast<char>(0x80 | (c & 0x3F)));
        } else if (c < 0x10000) {
            line.push_back(static_cast<char>(0xE0 | (c >> 12)));
            line.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F)));
            line.push_back(static_cast<char>(0x80 | (c & 0x3F)));
        } else {
            line.push_back('?');
        }
        if (line.size() > 4096) line.resize(4096);
    };

    // ---- virtual dispatch
    //
    // `w` is the arguments after `this`; for the two seeks, whose fpos comes
    // back in the caller's room, the room is w[0] and `this` goes after it.
    // A slot holding one of this side's three tables' own traps is answered
    // in place; anything else is the guest's, entered by its pointer.
    enum Kind { kKindBase, kKindString, kKindFile };
    std::function<bool(uint32_t, uint32_t, const std::vector<uint32_t>&, uint64_t*)> vcall;
    auto own = [&](int kind, uint32_t slot, uint32_t sb, const std::vector<uint32_t>& w,
                   uint64_t* out) -> bool {
        auto arg = [&](size_t i) -> uint32_t { return i < w.size() ? w[i] : 0; };
        *out = 0;
        switch (slot) {
        case kSImbue:
            return true;
        case kSSetbuf:
            *out = kind == kKindString ? strSetbuf(sb, arg(0), static_cast<int32_t>(arg(1))) : sb;
            return true;
        case kSSeekoff:
        case kSSeekpos: {
            const uint32_t room = arg(0);
            const int64_t off = static_cast<int64_t>(static_cast<uint64_t>(arg(1)) |
                                                     (static_cast<uint64_t>(arg(2)) << 32));
            int64_t got = -1;
            if (kind == kKindString) {
                got = slot == kSSeekoff ? strSeekoff(sb, off, arg(3), arg(4))
                                        : strSeekpos(sb, off, arg(35));
            } else if (kind == kKindFile) {
                const uint32_t way = slot == kSSeekoff ? arg(3) : 0;
                got = fileSeek(sb, off, way == 1 ? SEEK_CUR : way == 2 ? SEEK_END : SEEK_SET);
            }
            putPos(room, got);
            *out = room;
            return true;
        }
        case kSSync:
            if (kind == kKindFile) {
                if (WideFile* wf = fileOf(sb)) {
                    if (wf->f && ::fflush(wf->f) != 0) *out = kEof;
                }
            }
            return true;
        case kSShowmanyc:
            if (kind == kKindString) *out = strShowmanyc(sb);
            else if (kind == kKindFile) {
                const uint32_t g = rd(sb + kGptr), e = rd(sb + kEgptr);
                *out = e > g ? (e - g) / 4 : 0;
            }
            return true;
        case kSXsgetn: {
            // The base's: the get area while it has characters, uflow for the rest.
            const uint32_t s = arg(0);
            const int32_t n = static_cast<int32_t>(arg(1));
            int32_t done = 0;
            while (done < n) {
                const uint32_t g = rd(sb + kGptr), e = rd(sb + kEgptr);
                if (g && g < e) {
                    const uint32_t take = std::min<uint32_t>((e - g) / 4, static_cast<uint32_t>(n - done));
                    for (uint32_t i = 0; i < take; ++i) wr(s + 4 * static_cast<uint32_t>(done + i), rd(g + 4 * i));
                    wr(sb + kGptr, g + 4 * take);
                    done += static_cast<int32_t>(take);
                    continue;
                }
                uint64_t c = kEof;
                if (!vcall(sb, kSUflow, {}, &c)) return false;
                if (static_cast<uint32_t>(c) == kEof) break;
                wr(s + 4 * static_cast<uint32_t>(done), static_cast<uint32_t>(c));
                ++done;
            }
            *out = static_cast<uint32_t>(done);
            return true;
        }
        case kSUnderflow:
            *out = kind == kKindString ? strUnderflow(sb)
                   : kind == kKindFile ? fileUnderflow(sb)
                                       : kEof;
            return true;
        case kSUflow: {
            // The base's: underflow, and the character it found taken.
            uint64_t c = kEof;
            if (!vcall(sb, kSUnderflow, {}, &c)) return false;
            if (static_cast<uint32_t>(c) != kEof) {
                const uint32_t g = rd(sb + kGptr);
                if (g && g < rd(sb + kEgptr)) {
                    c = rd(g);
                    wr(sb + kGptr, g + 4);
                }
            }
            *out = static_cast<uint32_t>(c);
            return true;
        }
        case kSPbackfail:
            if (kind == kKindString) *out = strPbackfail(sb, arg(0));
            else if (kind == kKindFile) {
                const uint32_t eb = rd(sb + kEback), g = rd(sb + kGptr);
                if (eb < g) {
                    wr(sb + kGptr, g - 4);
                    if (arg(0) != kEof) wr(g - 4, arg(0));
                    *out = arg(0) == kEof ? 0 : arg(0);
                } else {
                    *out = kEof;
                }
            } else {
                *out = kEof;
            }
            return true;
        case kSXsputn: {
            // The base's: the put area while it has room, overflow for the rest.
            const uint32_t s = arg(0);
            const int32_t n = static_cast<int32_t>(arg(1));
            int32_t done = 0;
            while (done < n) {
                const uint32_t c = rd(s + 4 * static_cast<uint32_t>(done));
                const uint32_t p = rd(sb + kPptr);
                if (p && p < rd(sb + kEpptr)) {
                    wr(p, c);
                    wr(sb + kPptr, p + 4);
                } else {
                    uint64_t r = kEof;
                    if (!vcall(sb, kSOverflow, {c}, &r)) return false;
                    if (static_cast<uint32_t>(r) == kEof) break;
                }
                ++done;
            }
            *out = static_cast<uint32_t>(done);
            return true;
        }
        case kSOverflow:
            if (kind == kKindString) *out = strOverflow(sb, arg(0));
            else if (kind == kKindFile) *out = fileOverflow(sb, arg(0));
            else if (const int which = stdIndex(sb); which >= 0) {
                if (arg(0) != kEof) stdPut(which, arg(0));
                *out = arg(0) == kEof ? 0 : arg(0);
            } else {
                *out = kEof;
            }
            return true;
        default:
            return true;
        }
    };
    vcall = [&](uint32_t sb, uint32_t slot, const std::vector<uint32_t>& w, uint64_t* out) -> bool {
        *out = kEof;
        const uint32_t vp = rd(sb);
        const uint32_t fn = vp ? rd(vp + 4 * slot) : 0;
        if (!fn) return true;
        if (fn == rd(vt_strb + 8 + 4 * slot)) return own(kKindString, slot, sb, w, out);
        if (fn == rd(vt_fb + 8 + 4 * slot)) return own(kKindFile, slot, sb, w, out);
        if (fn == rd(vt_sb + 8 + 4 * slot)) return own(kKindBase, slot, sb, w, out);
        std::vector<uint32_t> whole;
        if (slot == kSSeekoff || slot == kSSeekpos) {
            whole.push_back(w.empty() ? 0 : w[0]);
            whole.push_back(sb);
            whole.insert(whole.end(), w.begin() + (w.empty() ? 0 : 1), w.end());
        } else {
            whole.push_back(sb);
            whole.insert(whole.end(), w.begin(), w.end());
        }
        const std::vector<uint32_t> core(whole.begin(), whole.begin() + std::min<size_t>(4, whole.size()));
        const std::vector<uint32_t> stack(whole.begin() + std::min<size_t>(4, whole.size()), whole.end());
        std::string why;
        if (!objc.callGuestPointer(fn, core, stack, out, &why)) {
            if (err) *err = "a guest wide streambuf's own virtual: " + why;
            return false;
        }
        return true;
    };

    // ---- the streambuf's public half, as <streambuf>'s inlines are written
    auto sgetc = [&](uint32_t sb, uint32_t* c) -> bool {
        const uint32_t g = rd(sb + kGptr);
        if (g && g < rd(sb + kEgptr)) {
            *c = rd(g);
            return true;
        }
        uint64_t r = kEof;
        if (!vcall(sb, kSUnderflow, {}, &r)) return false;
        *c = static_cast<uint32_t>(r);
        return true;
    };
    auto sbumpc = [&](uint32_t sb, uint32_t* c) -> bool {
        const uint32_t g = rd(sb + kGptr);
        if (g && g < rd(sb + kEgptr)) {
            *c = rd(g);
            wr(sb + kGptr, g + 4);
            return true;
        }
        uint64_t r = kEof;
        if (!vcall(sb, kSUflow, {}, &r)) return false;
        *c = static_cast<uint32_t>(r);
        return true;
    };
    auto sputc = [&](uint32_t sb, uint32_t c, uint32_t* got) -> bool {
        const uint32_t p = rd(sb + kPptr);
        if (p && p < rd(sb + kEpptr)) {
            wr(p, c);
            wr(sb + kPptr, p + 4);
            *got = c;
            return true;
        }
        uint64_t r = kEof;
        if (!vcall(sb, kSOverflow, {c}, &r)) return false;
        *got = static_cast<uint32_t>(r);
        return true;
    };
    // sputn: through xsputn when the class has its own, and the base's walk
    // otherwise -- which is the same thing, without a copy into guest memory.
    auto sputn = [&](uint32_t sb, const std::vector<uint32_t>& v, uint32_t* wrote) -> bool {
        *wrote = 0;
        const uint32_t vp = rd(sb);
        const uint32_t fn = vp ? rd(vp + 4 * kSXsputn) : 0;
        const bool theirs = fn && fn != rd(vt_sb + 8 + 4 * kSXsputn) &&
                            fn != rd(vt_strb + 8 + 4 * kSXsputn) &&
                            fn != rd(vt_fb + 8 + 4 * kSXsputn);
        if (theirs && !v.empty()) {
            const uint32_t tmp = heap_.alloc(4 * static_cast<uint32_t>(v.size()));
            if (!tmp) return false;
            memcpy(memory.host(tmp), v.data(), 4 * v.size());
            uint64_t r = 0;
            const bool ran = vcall(sb, kSXsputn, {tmp, static_cast<uint32_t>(v.size())}, &r);
            heap_.free(tmp);
            if (!ran) return false;
            *wrote = static_cast<uint32_t>(r);
            return true;
        }
        for (uint32_t c : v) {
            uint32_t got = kEof;
            if (!sputc(sb, c, &got)) return false;
            if (got == kEof) break;
            ++*wrote;
        }
        return true;
    };
    auto sputbackc = [&](uint32_t sb, uint32_t c, bool any, uint32_t* got) -> bool {
        const uint32_t eb = rd(sb + kEback), g = rd(sb + kGptr);
        if (eb < g && (any || rd(g - 4) == c)) {
            wr(sb + kGptr, g - 4);
            *got = rd(g - 4);
            return true;
        }
        uint64_t r = kEof;
        if (!vcall(sb, kSPbackfail, {any ? kEof : c}, &r)) return false;
        *got = static_cast<uint32_t>(r);
        return true;
    };
    auto pubsync = [&](uint32_t sb, bool* failed) -> bool {
        uint64_t r = 0;
        if (!vcall(sb, kSSync, {}, &r)) return false;
        *failed = static_cast<uint32_t>(r) == kEof;
        return true;
    };

    // ---- basic_ios<wchar_t>
    auto fillOf = [&](uint32_t ios) -> uint32_t {
        if (rd8(ios + kFillInit)) return rd(ios + kFill);
        wr(ios + kFill, ' ');
        wr8(ios + kFillInit, 1);
        return ' ';
    };
    // ios_base::_M_init's half and basic_ios::init's: the format state a new
    // stream starts with, the buffer, and badbit when there is none. _M_ctype
    // is the classic ctype<wchar_t>, which an inlined widen() reaches for;
    // the number facets stay null because nothing inline here uses them.
    auto iosInit = [&](uint32_t ios, uint32_t sb) {
        wr(ios + kFlags, kFmtSkipws | kFmtDec);
        wr(ios + kPrec, 6);
        wr(ios + kWidth, 0);
        wr(ios + kExcept, 0);
        wr(ios + kTie, 0);
        wr(ios + kFill, 0);
        wr8(ios + kFillInit, 0);
        wr(ios + kRdbuf, sb);
        wr(ios + kCtype, table("ios32 std::ctype<wchar_t>"));
        wr(ios + kState, sb ? 0u : kBadBit);
    };
    // ios_base's constructor, for an object this side lays out whole: every
    // field zero, the locale word too, before init gives them their values.
    auto iosMake = [&](uint32_t ios, uint32_t vptr, uint32_t sb) {
        zero(ios, kWIosSize);
        wr(ios, vptr);
        iosInit(ios, sb);
    };

    // ---- formatted output
    //
    // What a sentry and the padding in __ostream_insert and num_put make of a
    // run of characters: nothing unless the stream is good, the width honoured
    // with the fill on the side adjustfield says -- after a sign or a 0x for
    // internal -- and the width spent. A short write is badbit.
    auto flushIos = [&](uint32_t ios) -> bool {
        const uint32_t sb = rd(ios + kRdbuf);
        if (!sb) return true;
        bool failed = false;
        if (!pubsync(sb, &failed)) return false;
        if (failed) setstate(ios, kBadBit);
        return true;
    };
    auto insert = [&](uint32_t os, std::vector<uint32_t> body, bool numeric) -> bool {
        const uint32_t ios = iosOf(os);
        if (!ios) return true;
        if (rd(ios + kState) != 0) {
            setstate(ios, kFailBit);
            return true;
        }
        const int32_t width = static_cast<int32_t>(rd(ios + kWidth));
        if (width > 0 && static_cast<size_t>(width) > body.size()) {
            const uint32_t fill = fillOf(ios);
            const size_t pad = static_cast<size_t>(width) - body.size();
            const uint32_t adjust = rd(ios + kFlags) & (kFmtLeft | kInternal | kRight);
            size_t at = 0;
            if (adjust == kFmtLeft) {
                at = body.size();
            } else if (adjust == kInternal && numeric && !body.empty()) {
                if (body[0] == '-' || body[0] == '+') at = 1;
                else if (body.size() > 1 && body[0] == '0' && (body[1] == 'x' || body[1] == 'X')) at = 2;
            }
            body.insert(body.begin() + static_cast<long>(at), pad, fill);
        }
        wr(ios + kWidth, 0);
        const uint32_t sb = rd(ios + kRdbuf);
        if (!sb) {
            setstate(ios, kBadBit);
            return true;
        }
        uint32_t wrote = 0;
        if (!sputn(sb, body, &wrote)) return false;
        if (wrote != body.size()) setstate(ios, kBadBit);
        if (rd(ios + kFlags) & kUnitbuf) return flushIos(ios);
        return true;
    };
    // num_put's integers: the base the stream is set to, a sign only for a
    // signed type in decimal, and a base prefix only on a value that is not
    // zero -- libstdc++'s rule, and why a null pointer prints as "0".
    auto intText = [&](uint32_t ios, uint64_t raw, bool is_signed, bool is64) -> std::string {
        const uint32_t flags = rd(ios + kFlags);
        const uint32_t basef = flags & (kFmtHex | kFmtOct | kFmtDec);
        const unsigned base = basef == kFmtHex ? 16 : basef == kFmtOct ? 8 : 10;
        const int64_t sv = is64 ? static_cast<int64_t>(raw) : static_cast<int32_t>(raw);
        uint64_t uv = is64 ? raw : (raw & 0xFFFFFFFFu);
        const bool neg = is_signed && base == 10 && sv < 0;
        if (neg) uv = static_cast<uint64_t>(-sv);
        const char* dg = (flags & kFmtUppercase) ? "0123456789ABCDEF" : "0123456789abcdef";
        std::string digits;
        do {
            digits.insert(digits.begin(), dg[uv % base]);
            uv /= base;
        } while (uv);
        std::string pre;
        if (base == 10) {
            if (neg) pre = "-";
            else if (is_signed && (flags & kShowpos)) pre = "+";
        } else if ((flags & kFmtShowbase) && digits != "0") {
            if (base == 16) pre = (flags & kFmtUppercase) ? "0X" : "0x";
            else if (digits[0] != '0') pre = "0";
        }
        return pre + digits;
    };
    // num_put's floating point: the conversion floatfield names -- %f, %e,
    // or %g for neither -- with showpos, showpoint and uppercase, at the
    // stream's precision, six when it is negative.
    auto realText = [&](uint32_t ios, double v) -> std::string {
        const uint32_t flags = rd(ios + kFlags);
        int32_t prec = static_cast<int32_t>(rd(ios + kPrec));
        if (prec < 0) prec = 6;
        const uint32_t ff = flags & (kFixed | kScientific);
        std::string fmt = "%";
        if (flags & kShowpos) fmt += '+';
        if (flags & kShowpoint) fmt += '#';
        fmt += ".*";
        char conv = ff == kFixed ? 'f' : ff == kScientific ? 'e' : 'g';
        if (flags & kFmtUppercase) conv = static_cast<char>(toupper(conv));
        fmt += conv;
        char buf[512];
        snprintf(buf, sizeof buf, fmt.c_str(), std::min<int32_t>(prec, 100), v);
        return buf;
    };
    auto boolText = [&](uint32_t ios, bool v) -> std::string {
        if (rd(ios + kFlags) & kBoolalpha) return v ? "true" : "false";
        return v ? "1" : "0";
    };

    // ---- formatted input
    //
    // The sentry: failbit and nothing more on a stream that is not good, and
    // otherwise whitespace skipped when skipws is set, with eofbit and failbit
    // if the characters run out first.
    auto sentry = [&](uint32_t is, bool noskip, bool* good) -> bool {
        *good = false;
        const uint32_t ios = iosOf(is);
        if (!ios) return true;
        if (rd(ios + kState) != 0) {
            setstate(ios, kFailBit);
            return true;
        }
        const uint32_t sb = rd(ios + kRdbuf);
        if (!noskip && (rd(ios + kFlags) & kFmtSkipws) && sb) {
            uint32_t c = kEof;
            for (;;) {
                if (!sgetc(sb, &c)) return false;
                if (c == kEof || !cspace(c)) break;
                uint32_t gone = 0;
                if (!sbumpc(sb, &gone)) return false;
            }
            if (c == kEof) {
                setstate(ios, kEofBit | kFailBit);
                return true;
            }
        }
        *good = rd(ios + kState) == 0;
        if (!*good) setstate(ios, kFailBit);
        return true;
    };
    // The characters num_get would take for a number: a sign, a 0x where the
    // base field allows hexadecimal, then digits of the base -- or, for a
    // real number, digits, a point and an exponent. `base` is 0 for "as the
    // prefix says", which is a base field of none.
    auto numberRun = [&](uint32_t sb, bool real, int* base, std::string* run, bool* at_eof) -> bool {
        uint32_t c = kEof;
        if (!sgetc(sb, &c)) return false;
        auto take = [&]() -> bool {
            run->push_back(static_cast<char>(c));
            uint32_t gone = 0;
            if (!sbumpc(sb, &gone)) return false;
            return sgetc(sb, &c);
        };
        auto digit = [&](uint32_t d, int b) {
            if (d >= '0' && d <= '9') return static_cast<int>(d - '0') < b;
            return b == 16 && ((d >= 'a' && d <= 'f') || (d >= 'A' && d <= 'F'));
        };
        if (c == '+' || c == '-') {
            if (!take()) return false;
        }
        if (real) {
            while (c != kEof && c >= '0' && c <= '9') if (!take()) return false;
            if (c == '.') {
                if (!take()) return false;
                while (c != kEof && c >= '0' && c <= '9') if (!take()) return false;
            }
            if ((c == 'e' || c == 'E') && run->find_first_of("0123456789") != std::string::npos) {
                if (!take()) return false;
                if (c == '+' || c == '-') {
                    if (!take()) return false;
                }
                while (c != kEof && c >= '0' && c <= '9') if (!take()) return false;
            }
        } else {
            if ((*base == 0 || *base == 16) && c == '0') {
                if (!take()) return false;
                if (c == 'x' || c == 'X') {
                    if (!take()) return false;
                    *base = 16;
                } else if (*base == 0) {
                    *base = 8;
                }
            }
            if (*base == 0) *base = 10;
            while (c != kEof && digit(c, *base)) if (!take()) return false;
        }
        *at_eof = c == kEof;
        return true;
    };
    // The integer extractions: sign extended or not, 32 or 64 bits, and the
    // value left alone with failbit set when nothing converted or the number
    // does not fit -- gcc 4.2's num_get, which predates writing a zero.
    auto extractInt = [&](uint32_t is, uint32_t out, bool is_signed, unsigned bytes) -> bool {
        bool good = false;
        if (!sentry(is, false, &good)) return false;
        const uint32_t ios = iosOf(is);
        if (!good) return true;
        const uint32_t sb = rd(ios + kRdbuf);
        const uint32_t basef = rd(ios + kFlags) & (kFmtHex | kFmtOct | kFmtDec);
        int base = basef == kFmtHex ? 16 : basef == kFmtOct ? 8 : basef == kFmtDec ? 10 : 0;
        std::string run;
        bool at_eof = false;
        if (!numberRun(sb, false, &base, &run, &at_eof)) return false;
        uint32_t bits = at_eof ? kEofBit : 0;
        const char* begin = run.c_str();
        char* stop = nullptr;
        errno = 0;
        const bool neg = !run.empty() && run[0] == '-';
        long long sv = 0;
        unsigned long long uv = 0;
        if (is_signed) sv = strtoll(begin, &stop, base);
        else uv = strtoull(begin, &stop, base);
        const bool any = stop && stop != begin && run.find_first_of("0123456789abcdefABCDEF") != std::string::npos;
        bool fits_type = errno != ERANGE;
        if (is_signed && bytes == 2) fits_type = fits_type && sv >= INT16_MIN && sv <= INT16_MAX;
        if (is_signed && bytes == 4) fits_type = fits_type && sv >= INT32_MIN && sv <= INT32_MAX;
        if (!is_signed && bytes == 2) fits_type = fits_type && (neg ? true : uv <= UINT16_MAX);
        if (!is_signed && bytes == 4) fits_type = fits_type && (neg ? true : uv <= UINT32_MAX);
        if (!any || !fits_type) {
            bits |= kFailBit;
        } else if (fits(out, bytes) && memory.isWritable(out)) {
            const uint64_t v = is_signed ? static_cast<uint64_t>(sv) : uv;
            if (bytes == 2) memory.write<uint16_t>(out, static_cast<uint16_t>(v));
            else if (bytes == 4) memory.write<uint32_t>(out, static_cast<uint32_t>(v));
            else memory.write<uint64_t>(out, v);
        }
        if (bits) setstate(ios, bits);
        return true;
    };
    auto extractReal = [&](uint32_t is, uint32_t out, unsigned bytes) -> bool {
        bool good = false;
        if (!sentry(is, false, &good)) return false;
        const uint32_t ios = iosOf(is);
        if (!good) return true;
        const uint32_t sb = rd(ios + kRdbuf);
        int base = 10;
        std::string run;
        bool at_eof = false;
        if (!numberRun(sb, true, &base, &run, &at_eof)) return false;
        uint32_t bits = at_eof ? kEofBit : 0;
        const char* begin = run.c_str();
        char* stop = nullptr;
        const double v = strtod(begin, &stop);
        if (!stop || stop == begin) {
            bits |= kFailBit;
        } else if (fits(out, bytes) && memory.isWritable(out)) {
            if (bytes == 4) {
                const float f = static_cast<float>(v);
                uint32_t fb;
                memcpy(&fb, &f, 4);
                memory.write<uint32_t>(out, fb);
            } else {
                uint64_t db;
                memcpy(&db, &v, 8);
                memory.write<uint64_t>(out, db);
            }
        }
        if (bits) setstate(ios, bits);
        return true;
    };
    auto extractBool = [&](uint32_t is, uint32_t out) -> bool {
        const uint32_t ios = iosOf(is);
        if (!(rd(ios + kFlags) & kBoolalpha)) {
            // As a long, of which only 0 and 1 are a bool.
            const uint32_t tmp = heap_.alloc(4);
            if (!tmp) return false;
            memory.write<uint32_t>(tmp, 0xFFFFFFFFu);
            const bool ran = extractInt(is, tmp, true, 4);
            const uint32_t v = memory.read<uint32_t>(tmp);
            heap_.free(tmp);
            if (!ran) return false;
            if (!(rd(ios + kState) & kFailBit)) {
                if (v <= 1) wr8(out, v);
                else setstate(ios, kFailBit);
            }
            return true;
        }
        bool good = false;
        if (!sentry(is, false, &good)) return false;
        if (!good) return true;
        const uint32_t sb = rd(ios + kRdbuf);
        std::string word;
        uint32_t c = kEof;
        for (;;) {
            if (!sgetc(sb, &c)) return false;
            if (c == kEof || c > 0x7F || !isalpha(static_cast<int>(c))) break;
            word.push_back(static_cast<char>(c));
            uint32_t gone = 0;
            if (!sbumpc(sb, &gone)) return false;
            const bool may_t = std::string("true").compare(0, word.size(), word) == 0;
            const bool may_f = std::string("false").compare(0, word.size(), word) == 0;
            if (!may_t && !may_f) break;
            if (word == "true" || word == "false") break;
        }
        uint32_t bits = c == kEof ? kEofBit : 0;
        if (word == "true") wr8(out, 1);
        else if (word == "false") wr8(out, 0);
        else bits |= kFailBit;
        if (bits) setstate(ios, bits);
        return true;
    };
