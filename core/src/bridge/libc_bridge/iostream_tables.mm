// Part of core/src/bridge/libc_bridge.mm: libstdc++ iostreams: the vtables and typeinfo built in guest memory.
// ---- libstdc++ iostreams: the tables ---------------------------------------
//
// Sixteen of the staged apps link /usr/lib/libstdc++.6.dylib, which no iOS
// since 12 has had, so every iostreams vtable they name is this side's to
// supply. The census and the shims below both say that a table written from the
// class declarations would be worse than a refusal, because the guest would
// dispatch to the wrong slot with nothing saying so. These are not written
// from the declarations: every word below was read out of a staged binary, and
// tests/run_tests.py check_libstdcxx_vtable() counts the same facts back out.
//
// Where each fact comes from, one at a time:
//
//   * The virtual order. Three staged apps each *define* a basic_stringbuf
//     over an engine's own allocator -- a table named like
//     __ZTVSt15basic_stringbufIcSt11char_traitsIcEN6Engine9AllocatorIcEEE --
//     the same template over a different allocator, therefore the same table.
//     Read out of such a copy, the address point is two words in and
//     the virtuals run ~T(D1), ~T(D0), imbue, setbuf, seekoff, seekpos, sync,
//     showmanyc, xsgetn, underflow, uflow, pbackfail, xsputn, overflow. The
//     five the derived class leaves empty are imbue, sync, xsgetn, uflow and
//     xsputn -- and those are exactly the five basic_streambuf members two
//     staged apps bind through __data, a __data bind of a member
//     function being a vtable slot. Two independent readings agreeing.
//
//   * The address point being two words in for a streambuf, and twelve and
//     thirty-two bytes in for the two vptrs of an ostringstream.
//     A guest with an *inlined* basic_ostringstream destructor has the
//     whole ABI written out:
//
//         r0 <- [__ZTT ostringstream]      ; the VTT
//         r2 <- [__ZTV basic_stringbuf]
//         r1 = [r0]        ; VTT[0], the primary address point
//         obj[0] = r1
//         r1 = [r1 - 12]   ; the virtual-base offset, three words in front
//         r0 = [r0 + 12]   ; VTT[3], the virtual base's address point
//         [obj + r1] = r0  ; so obj[44] is basic_ios's vptr
//         obj[4] = r2 + 8  ; the stringbuf's own vptr, two words in
//
//     This is also the crash the family was refused over: with the VTT
//     unbound, `r1 - 12` is 0xfffffff4, which is what the log says.
//
//   * The offsets inside an ostringstream. A guest's own inlined constructor
//     calls basic_ios::basic_ios on `this + 0x2c`, the stringbuf
//     constructor on `this + 4`, and basic_ios::init(this + 0x2c, this + 4);
//     its cleanup path destroys the string at `this + 0x28` and the locale at
//     the inlined destructor's `obj + 32`. So: stringbuf at 4, basic_ios at 44,
//     _M_mode at stringbuf + 32, _M_string at stringbuf + 36, the locale at
//     streambuf + 28 -- which makes basic_streambuf exactly 32 bytes, six
//     buffer pointers behind the vptr and the locale on the end, as
//     <streambuf> declares them.
//
//   * The offsets inside a stringstream. A guest with the inlined destructor
//     builds one: the object at sp+36, `add r0, r0, #8` for the ostream it
//     inserts through, `add r1, r0, #12` for the stringbuf it asks str() of.
//     So basic_istream is 8 bytes (a vptr and _M_gcount) and the stringbuf
//     follows the two vptrs.
//
//   * sizeof(basic_ios<char>) = 136, which is the only number here that is
//     arithmetic rather than a read. Two frames agree with it: the
//     ostringstream shim above this has used 180 for the whole object since
//     it was written for Unity (180 = 44 + 136), and the inlined
//     destructor's stringstream sits at sp+36 with the next local at sp+224
//     (188 = 52 + 136). ios_base's own 112 of that is <bits/ios_base.h> as GCC 4.2
//     declares it -- vptr, precision, width, flags, exception,
//     streambuf_state, callbacks, _M_word_zero, eight _Words of local word
//     storage, word_size, word, locale -- and _M_streambuf_state landing at
//     +20 is what the ifstream and ostringstream shims above have been
//     writing the stream state to all along.
namespace {

// One word of a table: a literal, or a trap that names the function the slot
// holds. A trap is the one address in the guest's world that means "ask this
// side", which is what an unbound import already is -- see the C++ exception
// vtables in ObjCBridge, which are built the same way.
struct TableWord {
    int32_t value = 0;
    const char* trap = nullptr;
    TableWord(int32_t v) : value(v) {}
    TableWord(const char* t) : trap(t) {}
};

// Where the pieces of a stream sit, and the two enumerations the guest passes
// across. Named here rather than inside the shims because the file streams,
// which are shadowed by a host FILE* rather than laid out, use the same
// openmode bits and the same state word. Each number's source is in the block
// comment above; the ones read straight out of a guest are:
//
//   streambuf's locale at +28 and so 32 for the whole -- an inlined
//   ostringstream destructor destroys it at obj+32 with the stringbuf
//   at obj+4; _M_string at stringbuf+36 -- the same destructor reads the
//   string's data pointer at obj+40; _M_streambuf_state at basic_ios+20 --
//   a guest's PVR loader reads it through the virtual-base offset;
//   ios::in = 8 and ios::out = 0x10 -- a guest's stringbuf underflow
//   tests 8 and its ostringstream constructor ORs 0x10.
constexpr uint32_t kSbEback = 4, kSbGptr = 8, kSbEgptr = 12;
constexpr uint32_t kSbPbase = 16, kSbPptr = 20, kSbEpptr = 24;
constexpr uint32_t kSbLocale = 28, kSbSize = 32;
constexpr uint32_t kBufMode = 32, kBufString = 36, kBufSize = 40;
constexpr uint32_t kIosWidth = 8, kIosFlags = 12, kIosState = 20;
// basic_istream's own field, immediately behind its vptr: how many characters
// the last unformatted read extracted. gcount() is out of line and so is every
// function that sets it, which is what makes keeping it possible at all.
constexpr uint32_t kIsGcount = 4;
constexpr uint32_t kIosPrecision = 4, kIosFill = 116, kIosFillInit = 117;
constexpr uint32_t kIosStreambuf = 120, kIosSize = 136;
// ios_base's last word, the locale -- one pointer to a counted locale::_Impl
// -- and the first of the three facets basic_ios caches behind its buffer,
// the ctype<char> an inlined widen() reaches.
constexpr uint32_t kIosLocale = 108, kIosCtype = 124;
// std::ifstream and std::ofstream as libstdc++ lays them out on this
// platform: the vptr (and an ifstream's gcount), the filebuf at 8, and
// basic_ios after it. See the overStream lines for where the numbers come
// from. The filebuf's __basic_file -- a FILE* and a flag -- is 76 into it,
// behind the streambuf and the lock.
//
// Where basic_ios is depends on the compiler that built the guest, measured
// in five apps. clang's filebuf is 520 bytes: a guest news an ifstream as 664
// and keeps an ofstream in 664, so basic_ios is at 528. gcc 4.2's is 516: a
// guest reads an ifstream's eofbit inline at +544, so basic_ios is at 524; an
// fstream's state is read at +548 in a frame that holds 664 bytes, and an
// ofstream's filebuf is reached at +8 too. Both are 8
// + filebuf, and the fstream is the same with the ostream's vptr in front: 12 +
// 516 under gcc, 16 + 520 under clang. kFileStreamIos is clang's; see
// fileStreamLayout for the choice.
constexpr uint32_t kFileStreamBuf = 8, kFileStreamIos = 528, kFileStreamSize = 664;
constexpr uint32_t kFileStreamIosGcc = 524;
constexpr uint32_t kFileBufBasicFile = 76;
// The least each file stream can be, whichever layout the session settled
// on: the four-aligned filebuf's 516 bytes behind what stands in front of it
// -- a vptr in an ofstream, a vptr and gcount in an ifstream, both and the
// ostream's vptr in an fstream -- and basic_ios's 136. The layout is a guess
// made once a session from what the bundle says built it, and three guests
// clang built keep an fstream in exactly 664 bytes, its filebuf at 12 and a
// std::string in the next word; an ifstream of one of them has basic_ios at
// 524. So a field of basic_ios this side adds is written only where it ends
// inside these, wherever the session thinks basic_ios is. See seatIosLocale.
constexpr uint32_t kIfstreamLeast = 660, kOfstreamLeast = 656, kFstreamLeast = 664;
// std::fstream: the istream's vptr and gcount, the ostream's vptr at 8, then
// the filebuf -- at 12 and basic_ios at 528 under gcc, at 16 and 536 under
// clang. See the fstream constructor.
constexpr uint32_t kFstreamOstream = 8;
// _Ios_Openmode. app, ate, binary and trunc are the remaining bits of the same
// enum in <bits/ios_base.h>, in declaration order around the two that are
// attested.
constexpr uint32_t kModeApp = 0x01, kModeAte = 0x02, kModeBinary = 0x04;
constexpr uint32_t kModeIn = 0x08, kModeOut = 0x10, kModeTrunc = 0x20;
// _Ios_Iostate. failbit is 4 because the ifstream shim has been writing that
// for a failed open since it was written and the guests read it back; badbit
// and eofbit are the two below it in the same enum.
constexpr uint32_t kBadBit = 1, kEofBit = 2, kFailBit = 4;
// ios_base::fmtflags, <bits/ios_base.h>'s published order (boolalpha 1, dec 2,
// fixed 4, hex 8 ... showbase 0x200, uppercase 0x4000). Here rather than in the
// streams block because three shims outside it set a stream's initial flags --
// the file streams, the wide string stream, and libc++'s own init -- and a
// guest that sets std::hex and gets decimal is a wrong answer whichever one
// built the stream.
constexpr uint32_t kFmtBoolalpha = 0x0001;
constexpr uint32_t kFmtDec = 0x0002, kFmtHex = 0x0008, kFmtOct = 0x0040;
constexpr uint32_t kFmtLeft = 0x0020, kFmtShowbase = 0x0200;
constexpr uint32_t kFmtSkipws = 0x1000, kFmtUppercase = 0x4000;
// traits_type::eof(), which is -1 as an int.
constexpr uint32_t kEof = 0xFFFFFFFFu;

// A guest wchar_t string -- four bytes a character on iOS -- as UTF-8, and
// UTF-8 back as code points. The wide stdio calls format and scan through
// their narrow twins, and narrowing a character outside ASCII to '?' made
// every Japanese format string come out as question marks.
static std::string utf8OfWide(GuestMemory& memory, uint32_t ws, size_t most = 1u << 16) {
    std::string out;
    for (uint32_t p = ws, n = 0; n < most && memory.regionEnd(p) >= static_cast<uint64_t>(p) + 4;
         p += 4, ++n) {
        const uint32_t c = memory.read<uint32_t>(p);
        if (!c) break;
        if (c < 0x80) {
            out.push_back(static_cast<char>(c));
        } else if (c < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (c >> 6)));
            out.push_back(static_cast<char>(0x80 | (c & 0x3F)));
        } else if (c < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (c >> 12)));
            out.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (c & 0x3F)));
        } else if (c < 0x110000) {
            out.push_back(static_cast<char>(0xF0 | (c >> 18)));
            out.push_back(static_cast<char>(0x80 | ((c >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (c & 0x3F)));
        } else {
            out.push_back('?');
        }
    }
    return out;
}

static std::vector<uint32_t> pointsOfUtf8(const std::string& s) {
    std::vector<uint32_t> out;
    for (size_t i = 0; i < s.size();) {
        const uint8_t b = static_cast<uint8_t>(s[i]);
        const int len = b < 0x80 ? 1 : (b >> 5) == 6 ? 2 : (b >> 4) == 14 ? 3 : (b >> 3) == 30 ? 4 : 0;
        if (!len || i + len > s.size()) {  // not UTF-8: the byte as itself
            out.push_back(b);
            ++i;
            continue;
        }
        uint32_t c = len == 1 ? b : b & (0x7F >> len);
        for (int k = 1; k < len; ++k) c = (c << 6) | (static_cast<uint8_t>(s[i + k]) & 0x3F);
        out.push_back(c);
        i += len;
    }
    return out;
}
// Slots from a streambuf vtable's address point, in the order read out of
// a guest's own instantiation. Only the ones a shim dispatches through.
constexpr uint32_t kSlotSync = 6, kSlotUnderflow = 9, kSlotUflow = 10;
constexpr uint32_t kSlotPbackfail = 11, kSlotOverflow = 13;

// basic_streambuf<char>'s fourteen virtuals, in the order read out of a guest.
// The names are libstdc++'s own: the five in the middle that a derived class
// inherits are attested by guests' __data binds, and the rest are the same
// spelling with the class prefix changed -- `i` for streamsize, `x` for
// streamoff and `Pc`/`PKc` for the buffers, all of which a guest's own
// instantiation spells that way.
#define IOS32_SB_VIRTUALS(cls)                                         \
    cls "D1Ev", cls "D0Ev",                                            \
    "__ZNSt15basic_streambufIcSt11char_traitsIcEE5imbueERKSt6locale",   \
    cls "6setbufEPci",                                                 \
    cls "7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode",                 \
    cls "7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode",            \
    "__ZNSt15basic_streambufIcSt11char_traitsIcEE4syncEv",             \
    cls "9showmanycEv",                                                \
    "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsgetnEPci",         \
    cls "9underflowEv",                                                \
    "__ZNSt15basic_streambufIcSt11char_traitsIcEE5uflowEv",            \
    cls "9pbackfailEi",                                                \
    "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsputnEPKci",        \
    cls "8overflowEi"

}  // namespace

bool LibcBridge::ownsIostreamTable(const std::string& sym) {
    static const char* const kNames[] = {
        // The tables the staged apps actually import. Some load these out of
        // __nl_symbol_ptr and store them into objects they construct with
        // inlined constructors; others reach the type_infos through their own
        // vtables' second word.
        "__ZTVSt15basic_streambufIcSt11char_traitsIcEE",
        "__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE",
        "__ZTVSt9basic_iosIcSt11char_traitsIcEE",
        "__ZTTSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTISt15basic_streambufIcSt11char_traitsIcEE",
        "__ZTISo",
        "__ZTISi",
        // The rest of libstdc++'s that the 191-app survey found imported: the
        // VTTs an inlined constructor or destructor hands on, the tables an
        // inlined one stores, the type_infos a derived class's record names as
        // its base, and the facet ids and flag a guest takes the address of.
        "__ZTTSt18basic_stringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTTSt19basic_istringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTTSt14basic_ifstreamIcSt11char_traitsIcEE",
        "__ZTTSt14basic_ofstreamIcSt11char_traitsIcEE",
        "__ZTTSt13basic_fstreamIcSt11char_traitsIcEE",
        "__ZTTSt19basic_ostringstreamIwSt11char_traitsIwESaIwEE",
        // The wide family's, which the same inlined halves name: see the
        // wide streams' tables in iostreamTable.
        "__ZTVSt15basic_streambufIwSt11char_traitsIwEE",
        "__ZTVSt15basic_stringbufIwSt11char_traitsIwESaIwEE",
        "__ZTVSt13basic_filebufIwSt11char_traitsIwEE",
        "__ZTVSt9basic_iosIwSt11char_traitsIwEE",
        "__ZTVSt13basic_istreamIwSt11char_traitsIwEE",
        "__ZTVSt13basic_ostreamIwSt11char_traitsIwEE",
        "__ZTVSt14basic_iostreamIwSt11char_traitsIwEE",
        "__ZTVSt18basic_stringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTVSt19basic_istringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTVSt19basic_ostringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTTSt13basic_istreamIwSt11char_traitsIwEE",
        "__ZTTSt13basic_ostreamIwSt11char_traitsIwEE",
        "__ZTTSt14basic_iostreamIwSt11char_traitsIwEE",
        "__ZTTSt18basic_stringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTTSt19basic_istringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTISt15basic_streambufIwSt11char_traitsIwEE",
        "__ZTISt15basic_stringbufIwSt11char_traitsIwESaIwEE",
        "__ZTISt13basic_filebufIwSt11char_traitsIwEE",
        "__ZTISt9basic_iosIwSt11char_traitsIwEE",
        "__ZTISt13basic_istreamIwSt11char_traitsIwEE",
        "__ZTISt13basic_ostreamIwSt11char_traitsIwEE",
        "__ZTISt14basic_iostreamIwSt11char_traitsIwEE",
        "__ZTISt18basic_stringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTISt19basic_istringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTISt19basic_ostringstreamIwSt11char_traitsIwESaIwEE",
        "__ZTISt14basic_ifstreamIwSt11char_traitsIwEE",
        "__ZTISt14basic_ofstreamIwSt11char_traitsIwEE",
        "__ZTISt8numpunctIwE",
        "__ZTISt7collateIcE",
        "__ZTVSt7collateIcE",
        "__ZNSt7collateIcE2idE",
        "__ZTISt8messagesIcE",
        "__ZTVSt8messagesIcE",
        "__ZNSt8messagesIcE2idE",
        "__ZTVSt8numpunctIwE",
        "__ZNSt8numpunctIwE2idE",
        "__ZTTSi",
        "__ZTTSo",
        "__ZTTSd",
        "__ZTVSi",
        "__ZTVSo",
        "__ZTVSd",
        "__ZTVSt14basic_ifstreamIcSt11char_traitsIcEE",
        "__ZTVSt14basic_ofstreamIcSt11char_traitsIcEE",
        "__ZTVSt13basic_fstreamIcSt11char_traitsIcEE",
        "__ZTVSt13basic_filebufIcSt11char_traitsIcEE",
        "__ZTVSt18basic_stringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTVSt19basic_istringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTVSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTISd",
        "__ZTISt18basic_stringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTISt19basic_istringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTISt19basic_ostringstreamIcSt11char_traitsIcESaIcEE",
        "__ZTISt13basic_filebufIcSt11char_traitsIcEE",
        "__ZTISt14basic_ifstreamIcSt11char_traitsIcEE",
        "__ZTISt14basic_ofstreamIcSt11char_traitsIcEE",
        "__ZTISt13basic_fstreamIcSt11char_traitsIcEE",
        "__ZTISt10ostrstream",
        "__ZTISt9strstream",
        "__ZTISt12strstreambuf",
        "__ZTISt10istrstream",
        "__ZTVSt10istrstream",
        "__ZTTSt10istrstream",
        "__ZTISt5ctypeIcE",
        "__ZTISt5ctypeIwE",
        "__ZTISt8numpunctIcE",
        "__ZTISt7codecvtIwc11__mbstate_tE",
        "__ZTISt7codecvtIcc11__mbstate_tE",
        "__ZTVSt5ctypeIcE",
        "__ZTVSt5ctypeIwE",
        "__ZTVSt8numpunctIcE",
        "__ZTVSt7codecvtIwc11__mbstate_tE",
        "__ZTVSt7codecvtIcc11__mbstate_tE",
        "__ZNSt5ctypeIcE2idE",
        "__ZNSt5ctypeIwE2idE",
        "__ZNSt8numpunctIcE2idE",
        "__ZNSt7codecvtIwc11__mbstate_tE2idE",
        "__ZNSt7codecvtIcc11__mbstate_tE2idE",
        "__ZNSt8ios_base5fixedE",
        "__ZNSt8ios_base9boolalphaE", "__ZNSt8ios_base3decE", "__ZNSt8ios_base3hexE",
        "__ZNSt8ios_base8internalE", "__ZNSt8ios_base4leftE", "__ZNSt8ios_base3octE",
        "__ZNSt8ios_base5rightE", "__ZNSt8ios_base10scientificE", "__ZNSt8ios_base8showbaseE",
        "__ZNSt8ios_base9showpointE", "__ZNSt8ios_base7showposE", "__ZNSt8ios_base6skipwsE",
        "__ZNSt8ios_base7unitbufE", "__ZNSt8ios_base9uppercaseE", "__ZNSt8ios_base11adjustfieldE",
        "__ZNSt8ios_base9basefieldE", "__ZNSt8ios_base10floatfieldE", "__ZNSt8ios_base6badbitE",
        "__ZNSt8ios_base6eofbitE", "__ZNSt8ios_base7failbitE", "__ZNSt8ios_base7goodbitE",
        "__ZNSt8ios_base3appE", "__ZNSt8ios_base3ateE", "__ZNSt8ios_base6binaryE",
        "__ZNSt8ios_base2inE", "__ZNSt8ios_base3outE", "__ZNSt8ios_base5truncE",
        "__ZNSt8ios_base3begE", "__ZNSt8ios_base3curE", "__ZNSt8ios_base3endE",
        // And libc++'s. The claim is what routes a name here at all -- the
        // bind loop gathers what to build from what this answers yes to --
        // and it is also what keeps the inspection fallback away from these.
        // The host really does export every one of them: dlsym on this
        // machine answers _ZTINSt3__113basic_ostreamIcNS_11char_traitsIcEEEE,
        // the streambuf's, the ostream's vtable and ctype<char>::id, all at
        // 64-bit addresses a 32-bit guest cannot hold. Nothing is handed over
        // today, because byInspection also asks whether what it found is a
        // registered class and a type_info is not one -- but that is a second
        // test standing in for this one, and the C++ exception classes next
        // door are claimed rather than left to it for exactly that reason.
        "__ZTINSt3__115basic_streambufIcNS_11char_traitsIcEEEE",
        "__ZTINSt3__113basic_istreamIcNS_11char_traitsIcEEEE",
        "__ZTINSt3__113basic_ostreamIcNS_11char_traitsIcEEEE",
        "__ZTINSt3__114basic_iostreamIcNS_11char_traitsIcEEEE",
        "__ZTVNSt3__113basic_ostreamIcNS_11char_traitsIcEEEE",
        "__ZTINSt3__119__shared_weak_countE",
        "__ZNSt3__15ctypeIcE2idE",
        // The rest of libc++'s the survey found: the stream and ios tables an
        // inlined constructor stores, the wide streams' type_infos, and the
        // facets' ids and type_infos.
        "__ZTVNSt3__19basic_iosIcNS_11char_traitsIcEEEE",
        "__ZTVNSt3__18ios_baseE",
        "__ZTINSt3__18ios_baseE",
        "__ZTINSt3__19basic_iosIcNS_11char_traitsIcEEEE",
        "__ZTVNSt3__113basic_istreamIcNS_11char_traitsIcEEEE",
        "__ZTINSt3__113basic_istreamIwNS_11char_traitsIwEEEE",
        "__ZTINSt3__113basic_ostreamIwNS_11char_traitsIwEEEE",
        "__ZTINSt3__115basic_streambufIwNS_11char_traitsIwEEEE",
        "__ZNSt3__17codecvtIcc11__mbstate_tE2idE",
        "__ZNSt3__18numpunctIcE2idE",
        "__ZNSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
        "__ZNSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE2idE",
        "__ZNSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
        "__ZNSt3__15ctypeIwE2idE",
        "__ZNSt3__17codecvtIwc11__mbstate_tE2idE",
        "__ZNSt3__17collateIcE2idE",
        "__ZNSt3__17collateIwE2idE",
        "__ZNSt3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
        "__ZTINSt3__17codecvtIwc11__mbstate_tEE",
        "__ZTINSt3__18numpunctIcEE",
        "__ZTINSt3__114__codecvt_utf8IwEE",
        "__ZTINSt3__120__codecvt_utf8_utf16IDsEE",
        "__ZTINSt3__114error_categoryE",
        "__ZTINSt3__117__assoc_sub_stateE",
        "__ZTVNSt3__117__assoc_sub_stateE",
        "__ZTVNSt3__114__shared_countE",
        "__ZTVNSt3__119__shared_weak_countE",
    };
    for (const char* n : kNames)
        if (sym == n) return true;
    return false;
}

uint32_t LibcBridge::iostreamTable(const std::string& sym, const Loader& loader,
                                   ObjCBridge& objc) {
    // Built as one group, on the first ask of any of its names, and never
    // again: an ostringstream's VTT names its own vtable and a construction
    // vtable, the vtables name their type_infos, and a second copy of any of
    // them would be a second class as far as the guest's dispatch and its RTTI
    // are concerned. The map is the built flag as well as the answer, because
    // every name goes in whether or not the allocation behind it succeeded.
    //
    // ownsIostreamTable is a shorter list than this: it names only what the
    // bind loop should route here. The tables for the three string streams are
    // in the group without being in that list, because no app imports one --
    // they are stored into an object by a constructor on this side.
    if (!cxx_iostream_tables_.empty()) {
        auto have = cxx_iostream_tables_.find(sym);
        return have == cxx_iostream_tables_.end() ? 0 : have->second;
    }
    GuestMemory& memory = *heap_.memory();

    // The vptr a type_info of a class with no recorded bases carries. Taken
    // from a record the C++ runtime next door has already built rather than
    // minted here, because identity is the whole of what a type_info
    // comparison is and two copies of __class_type_info's vtable would be two
    // kinds of type_info.
    uint32_t class_ti_vptr = 0;
    if (uint32_t exc = objc.cxxRuntimeSymbol("__ZTISt9exception"))
        class_ti_vptr = memory.read<uint32_t>(exc);

    // A type_info: the vptr and the mangled name with the __ZTI taken off.
    //
    // No base graph, and that is a named refusal rather than an oversight.
    // basic_ostream derives virtually from basic_ios, so its real record is a
    // __vmi_class_type_info with the base offsets in it, and this side has no
    // reading of that shape to copy. What these are for is that a vtable's
    // second word not be zero: an unbound one is a null dereference at the
    // first typeid, and none of the four apps does a dynamic_cast across the
    // stream hierarchy. One that did would be answered "no" wrongly.
    auto typeInfo = [&](const char* name) -> uint32_t {
        const uint32_t at = heap_.alloc(12);
        if (!at) return 0;
        memset(memory.host(at), 0, 12);
        const uint32_t text = heap_.alloc(static_cast<uint32_t>(strlen(name)) + 1);
        if (text) memcpy(memory.host(text), name, strlen(name) + 1);
        memory.write<uint32_t>(at, class_ti_vptr);
        memory.write<uint32_t>(at + 4, text);
        return at;
    };
    auto table = [&](std::initializer_list<TableWord> words) -> uint32_t {
        const uint32_t n = static_cast<uint32_t>(words.size());
        const uint32_t at = heap_.alloc(n * 4);
        if (!at) return 0;
        uint32_t i = 0;
        for (const TableWord& w : words) {
            memory.write<uint32_t>(
                at + i * 4,
                w.trap ? loader.trapForSymbol(w.trap) : static_cast<uint32_t>(w.value));
            ++i;
        }
        return at;
    };

    auto& out = cxx_iostream_tables_;
    const uint32_t ti_streambuf =
        typeInfo("St15basic_streambufIcSt11char_traitsIcEE");
    const uint32_t ti_stringbuf =
        typeInfo("St15basic_stringbufIcSt11char_traitsIcESaIcEE");
    const uint32_t ti_ios = typeInfo("St9basic_iosIcSt11char_traitsIcEE");
    const uint32_t ti_ostream = typeInfo("So");
    const uint32_t ti_istream = typeInfo("Si");
    const uint32_t ti_oss =
        typeInfo("St19basic_ostringstreamIcSt11char_traitsIcESaIcEE");
    const uint32_t ti_iss =
        typeInfo("St19basic_istringstreamIcSt11char_traitsIcESaIcEE");
    const uint32_t ti_ss =
        typeInfo("St18basic_stringstreamIcSt11char_traitsIcESaIcEE");
    out["__ZTISt15basic_streambufIcSt11char_traitsIcEE"] = ti_streambuf;
    out["__ZTISt15basic_stringbufIcSt11char_traitsIcESaIcEE"] = ti_stringbuf;
    out["__ZTISt9basic_iosIcSt11char_traitsIcEE"] = ti_ios;
    out["__ZTISo"] = ti_ostream;
    out["__ZTISi"] = ti_istream;

    out["__ZTVSt15basic_streambufIcSt11char_traitsIcEE"] = table({
        0, static_cast<int32_t>(ti_streambuf),
        IOS32_SB_VIRTUALS("__ZNSt15basic_streambufIcSt11char_traitsIcEE"),
    });
    out["__ZTVSt15basic_stringbufIcSt11char_traitsIcESaIcEE"] = table({
        0, static_cast<int32_t>(ti_stringbuf),
        IOS32_SB_VIRTUALS("__ZNSt15basic_stringbufIcSt11char_traitsIcESaIcEE"),
    });
    // basic_ios's only virtual is the destructor it gets from ios_base, which
    // is its primary base and carries the vptr. Two slots, address point two
    // words in, the same as a streambuf's.
    out["__ZTVSt9basic_iosIcSt11char_traitsIcEE"] = table({
        0, static_cast<int32_t>(ti_ios),
        "__ZNSt9basic_iosIcSt11char_traitsIcEED1Ev",
        "__ZNSt9basic_iosIcSt11char_traitsIcEED0Ev",
    });
    // The ostringstream's own table and the construction table its VTT points
    // at, both in the ten-word shape read out of a guest's own copies:
    // virtual-base offset, offset-to-top, type_info, ~T, ~T-delete for the
    // primary; then the same five again for the virtual base, with both offsets
    // negated and the destructors reached through the virtual-base thunks. 44
    // is the offset a guest's own constructor uses.
    const uint32_t oss = table({
        44, 0, static_cast<int32_t>(ti_oss),
        "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZNSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED0Ev",
        -44, -44, static_cast<int32_t>(ti_oss),
        "__ZTv0_n12_NSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZTv0_n12_NSt19basic_ostringstreamIcSt11char_traitsIcESaIcEED0Ev",
    });
    const uint32_t oss_ctor = table({
        44, 0, static_cast<int32_t>(ti_ostream),
        "__ZNSoD1Ev", "__ZNSoD0Ev",
        -44, -44, static_cast<int32_t>(ti_ostream),
        "__ZTv0_n12_NSoD1Ev", "__ZTv0_n12_NSoD0Ev",
    });
    out["__ZTVSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE"] = oss;
    out["__ZTCSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE0_So"] = oss_ctor;
    // And the VTT, whose four entries a guest's own copy gives exactly: the
    // complete object's two address points with the construction vtable's two
    // between them.
    out["__ZTTSt19basic_ostringstreamIcSt11char_traitsIcESaIcEE"] =
        (oss && oss_ctor) ? table({static_cast<int32_t>(oss + 12),
                                   static_cast<int32_t>(oss_ctor + 12),
                                   static_cast<int32_t>(oss_ctor + 32),
                                   static_cast<int32_t>(oss + 32)})
                          : 0;
    // The other two string streams, in the same shape with their own
    // virtual-base offsets. An istringstream is basic_istream's vptr and
    // _M_gcount, then the stringbuf, so 48; the two are arithmetic over
    // numbers that are read rather than reads of their own, and the arithmetic
    // is checked by the third: a guest's inlined stringstream puts its ostream
    // at +8 and its stringbuf at +12, which is 8 for an istream and 40 for a
    // stringbuf, and 12 + 40 = 52 is where its basic_ios has to start.
    out["__ZTVSt19basic_istringstreamIcSt11char_traitsIcESaIcEE"] = table({
        48, 0, static_cast<int32_t>(ti_iss),
        "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZNSt19basic_istringstreamIcSt11char_traitsIcESaIcEED0Ev",
        -48, -48, static_cast<int32_t>(ti_iss),
        "__ZTv0_n12_NSt19basic_istringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZTv0_n12_NSt19basic_istringstreamIcSt11char_traitsIcESaIcEED0Ev",
    });
    // A stringstream has three sub-tables rather than two, because
    // basic_iostream has a second, non-virtual base: the istream's vptr is the
    // primary, the ostream's is a secondary eight bytes in, and the virtual
    // base is behind the stringbuf. The middle one carries the offset that
    // makes __ostream_insert work at all -- an insertion arrives on the
    // ostream at obj+8 and finds basic_ios by adding the word three in front
    // of *that* vptr, which must therefore be 44 rather than 52. The shape is
    // the Itanium ABI's; the non-virtual thunk it puts in the second
    // sub-table's destructor slots is attested by a guest that imports libc++'s
    // __ZThn8_NSt3__114basic_iostream...D1Ev for the same base at the same
    // offset.
    out["__ZTVSt18basic_stringstreamIcSt11char_traitsIcESaIcEE"] = table({
        52, 0, static_cast<int32_t>(ti_ss),
        "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZNSt18basic_stringstreamIcSt11char_traitsIcESaIcEED0Ev",
        44, -8, static_cast<int32_t>(ti_ss),
        "__ZThn8_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZThn8_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED0Ev",
        -52, -52, static_cast<int32_t>(ti_ss),
        "__ZTv0_n12_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED1Ev",
        "__ZTv0_n12_NSt18basic_stringstreamIcSt11char_traitsIcESaIcEED0Ev",
    });
    out["__ZTISt18basic_stringstreamIcSt11char_traitsIcESaIcEE"] = ti_ss;

    // ---- the VTTs the rest of the streams' inlined halves read
    //
    // Twenty-one apps import the stringstream's VTT, nine the istringstream's
    // and a dozen the file streams' -- every one of them because a constructor
    // or destructor of that class was inlined into the app and hands the VTT,
    // or a slice of it, to the base-object constructor or destructor it still
    // calls. None of the staged apps defines one of these over its own
    // allocator the way a guest can define the ostringstream's, so there is no
    // copy to read; the order is the Itanium ABI's, which is fixed by the
    // hierarchy's shape alone. It was reproduced by compiling classes of the
    // same shape and the same sizes for armv7 with clang, and the ostringstream
    // VTT that gives is the guest's own copy above word for word -- which is
    // the check that the method gives the ABI's answer and not clang's.
    //
    // Two shapes. A class over basic_istream or basic_ostream has a ten-word
    // table and a four-entry VTT; one over basic_iostream has three sub-tables,
    // three construction tables and a ten-entry VTT. `vb` is where basic_ios
    // starts, which is everything in front of it: 8 for basic_istream's vptr
    // and _M_gcount, 4 for basic_ostream's vptr, 12 for an iostream's two, and
    // then the buffer -- a stringbuf's 40, a filebuf's 516, a strstreambuf's
    // 44. The filebuf is <fstream>'s members over Darwin's types: the 32-byte
    // streambuf, a 44-byte pthread_mutex_t, the 8-byte __basic_file, the mode,
    // three 128-byte mbstate_t, and fourteen words and flags after them.
    const uint32_t ti_iostream = typeInfo("Sd");
    out["__ZTISd"] = ti_iostream;
    auto overStream = [&](const char* cls, uint32_t ti, int32_t vb, bool istream,
                          const char* vtable, const char* ctor, const char* vtt) {
        const std::string c = cls;
        const uint32_t ti_base = istream ? ti_istream : ti_ostream;
        const char* base = istream ? "Si" : "So";
        const std::string b = std::string("__ZNS") + base, tb = std::string("__ZTv0_n12_NS") + base;
        // Built names, held where their addresses stay put until table() has
        // turned each into a trap; trapForSymbol copies what it is given.
        std::deque<std::string> names;
        auto keep = [&](const std::string& s) { names.push_back(s); return names.back().c_str(); };
        const uint32_t vt = table({
            vb, 0, static_cast<int32_t>(ti),
            keep("__ZN" + c + "D1Ev"), keep("__ZN" + c + "D0Ev"),
            -vb, -vb, static_cast<int32_t>(ti),
            keep("__ZTv0_n12_N" + c + "D1Ev"), keep("__ZTv0_n12_N" + c + "D0Ev"),
        });
        const uint32_t cv = table({
            vb, 0, static_cast<int32_t>(ti_base),
            keep(b + "D1Ev"), keep(b + "D0Ev"),
            -vb, -vb, static_cast<int32_t>(ti_base),
            keep(tb + "D1Ev"), keep(tb + "D0Ev"),
        });
        out[vtable] = vt;
        if (ctor) out[ctor] = cv;
        out[vtt] = (vt && cv) ? table({static_cast<int32_t>(vt + 12),
                                       static_cast<int32_t>(cv + 12),
                                       static_cast<int32_t>(cv + 32),
                                       static_cast<int32_t>(vt + 32)})
                              : 0;
    };
    auto overIostream = [&](const char* cls, uint32_t ti, int32_t vb, const char* vtable,
                            const char* vtt) {
        const std::string c = cls;
        std::deque<std::string> names;
        auto keep = [&](const std::string& s) { names.push_back(s); return names.back().c_str(); };
        const uint32_t vt = table({
            vb, 0, static_cast<int32_t>(ti),
            keep("__ZN" + c + "D1Ev"), keep("__ZN" + c + "D0Ev"),
            vb - 8, -8, static_cast<int32_t>(ti),
            keep("__ZThn8_N" + c + "D1Ev"), keep("__ZThn8_N" + c + "D0Ev"),
            -vb, -vb, static_cast<int32_t>(ti),
            keep("__ZTv0_n12_N" + c + "D1Ev"), keep("__ZTv0_n12_N" + c + "D0Ev"),
        });
        const uint32_t c_ios = table({
            vb, 0, static_cast<int32_t>(ti_iostream),
            "__ZNSdD1Ev", "__ZNSdD0Ev",
            vb - 8, -8, static_cast<int32_t>(ti_iostream),
            "__ZThn8_NSdD1Ev", "__ZThn8_NSdD0Ev",
            -vb, -vb, static_cast<int32_t>(ti_iostream),
            "__ZTv0_n12_NSdD1Ev", "__ZTv0_n12_NSdD0Ev",
        });
        const uint32_t c_is = table({
            vb, 0, static_cast<int32_t>(ti_istream), "__ZNSiD1Ev", "__ZNSiD0Ev",
            -vb, -vb, static_cast<int32_t>(ti_istream),
            "__ZTv0_n12_NSiD1Ev", "__ZTv0_n12_NSiD0Ev",
        });
        const uint32_t c_os = table({
            vb - 8, 0, static_cast<int32_t>(ti_ostream), "__ZNSoD1Ev", "__ZNSoD0Ev",
            8 - vb, 8 - vb, static_cast<int32_t>(ti_ostream),
            "__ZTv0_n12_NSoD1Ev", "__ZTv0_n12_NSoD0Ev",
        });
        out[vtable] = vt;
        out[vtt] = (vt && c_ios && c_is && c_os)
                       ? table({static_cast<int32_t>(vt + 12),
                                static_cast<int32_t>(c_ios + 12),
                                static_cast<int32_t>(c_is + 12),
                                static_cast<int32_t>(c_is + 32),
                                static_cast<int32_t>(c_os + 12),
                                static_cast<int32_t>(c_os + 32),
                                static_cast<int32_t>(c_ios + 52),
                                static_cast<int32_t>(c_ios + 32),
                                static_cast<int32_t>(vt + 52),
                                static_cast<int32_t>(vt + 32)})
                       : 0;
    };
    // The three bases themselves. basic_istream and basic_ostream are each
    // one sub-table pair over basic_ios; basic_iostream is the three-table
    // shape with nothing in front of basic_ios but its two vptrs and
    // _M_gcount, and its VTT is the inner seven entries of the shape above.
    {
        const uint32_t is_vt = table({
            8, 0, static_cast<int32_t>(ti_istream), "__ZNSiD1Ev", "__ZNSiD0Ev",
            -8, -8, static_cast<int32_t>(ti_istream),
            "__ZTv0_n12_NSiD1Ev", "__ZTv0_n12_NSiD0Ev",
        });
        const uint32_t os_vt = table({
            4, 0, static_cast<int32_t>(ti_ostream), "__ZNSoD1Ev", "__ZNSoD0Ev",
            -4, -4, static_cast<int32_t>(ti_ostream),
            "__ZTv0_n12_NSoD1Ev", "__ZTv0_n12_NSoD0Ev",
        });
        out["__ZTVSi"] = is_vt;
        out["__ZTVSo"] = os_vt;
        out["__ZTTSi"] = is_vt ? table({static_cast<int32_t>(is_vt + 12),
                                        static_cast<int32_t>(is_vt + 32)})
                               : 0;
        out["__ZTTSo"] = os_vt ? table({static_cast<int32_t>(os_vt + 12),
                                        static_cast<int32_t>(os_vt + 32)})
                               : 0;
        const uint32_t ios_vt = table({
            12, 0, static_cast<int32_t>(ti_iostream), "__ZNSdD1Ev", "__ZNSdD0Ev",
            4, -8, static_cast<int32_t>(ti_iostream), "__ZThn8_NSdD1Ev", "__ZThn8_NSdD0Ev",
            -12, -12, static_cast<int32_t>(ti_iostream),
            "__ZTv0_n12_NSdD1Ev", "__ZTv0_n12_NSdD0Ev",
        });
        const uint32_t c_is = table({
            12, 0, static_cast<int32_t>(ti_istream), "__ZNSiD1Ev", "__ZNSiD0Ev",
            -12, -12, static_cast<int32_t>(ti_istream),
            "__ZTv0_n12_NSiD1Ev", "__ZTv0_n12_NSiD0Ev",
        });
        const uint32_t c_os = table({
            4, 0, static_cast<int32_t>(ti_ostream), "__ZNSoD1Ev", "__ZNSoD0Ev",
            -4, -4, static_cast<int32_t>(ti_ostream),
            "__ZTv0_n12_NSoD1Ev", "__ZTv0_n12_NSoD0Ev",
        });
        out["__ZTVSd"] = ios_vt;
        out["__ZTTSd"] = (ios_vt && c_is && c_os)
                             ? table({static_cast<int32_t>(ios_vt + 12),
                                      static_cast<int32_t>(c_is + 12),
                                      static_cast<int32_t>(c_is + 32),
                                      static_cast<int32_t>(c_os + 12),
                                      static_cast<int32_t>(c_os + 32),
                                      static_cast<int32_t>(ios_vt + 52),
                                      static_cast<int32_t>(ios_vt + 32)})
                             : 0;
    }
    // The stringstream's own table is the one above; what it lacked was the
    // construction tables and the VTT. Built here over that same table so
    // that a stream constructed on this side and one destroyed inline by the
    // guest agree about every vptr.
    {
        const uint32_t ss = out["__ZTVSt18basic_stringstreamIcSt11char_traitsIcESaIcEE"];
        const int32_t vb = 52;
        const uint32_t c_ios = table({
            vb, 0, static_cast<int32_t>(ti_iostream), "__ZNSdD1Ev", "__ZNSdD0Ev",
            vb - 8, -8, static_cast<int32_t>(ti_iostream), "__ZThn8_NSdD1Ev", "__ZThn8_NSdD0Ev",
            -vb, -vb, static_cast<int32_t>(ti_iostream),
            "__ZTv0_n12_NSdD1Ev", "__ZTv0_n12_NSdD0Ev",
        });
        const uint32_t c_is = table({
            vb, 0, static_cast<int32_t>(ti_istream), "__ZNSiD1Ev", "__ZNSiD0Ev",
            -vb, -vb, static_cast<int32_t>(ti_istream),
            "__ZTv0_n12_NSiD1Ev", "__ZTv0_n12_NSiD0Ev",
        });
        const uint32_t c_os = table({
            vb - 8, 0, static_cast<int32_t>(ti_ostream), "__ZNSoD1Ev", "__ZNSoD0Ev",
            8 - vb, 8 - vb, static_cast<int32_t>(ti_ostream),
            "__ZTv0_n12_NSoD1Ev", "__ZTv0_n12_NSoD0Ev",
        });
        out["__ZTCSt18basic_stringstreamIcSt11char_traitsIcESaIcEE0_Sd"] = c_ios;
        out["__ZTCSt18basic_stringstreamIcSt11char_traitsIcESaIcEE0_Si"] = c_is;
        out["__ZTCSt18basic_stringstreamIcSt11char_traitsIcESaIcEE8_So"] = c_os;
        out["__ZTTSt18basic_stringstreamIcSt11char_traitsIcESaIcEE"] =
            (ss && c_ios && c_is && c_os)
                ? table({static_cast<int32_t>(ss + 12), static_cast<int32_t>(c_ios + 12),
                         static_cast<int32_t>(c_is + 12), static_cast<int32_t>(c_is + 32),
                         static_cast<int32_t>(c_os + 12), static_cast<int32_t>(c_os + 32),
                         static_cast<int32_t>(c_ios + 52), static_cast<int32_t>(c_ios + 32),
                         static_cast<int32_t>(ss + 52), static_cast<int32_t>(ss + 32)})
                : 0;
        const uint32_t iss = out["__ZTVSt19basic_istringstreamIcSt11char_traitsIcESaIcEE"];
        const uint32_t c_iss = table({
            48, 0, static_cast<int32_t>(ti_istream), "__ZNSiD1Ev", "__ZNSiD0Ev",
            -48, -48, static_cast<int32_t>(ti_istream),
            "__ZTv0_n12_NSiD1Ev", "__ZTv0_n12_NSiD0Ev",
        });
        out["__ZTCSt19basic_istringstreamIcSt11char_traitsIcESaIcEE0_Si"] = c_iss;
        out["__ZTTSt19basic_istringstreamIcSt11char_traitsIcESaIcEE"] =
            (iss && c_iss) ? table({static_cast<int32_t>(iss + 12),
                                    static_cast<int32_t>(c_iss + 12),
                                    static_cast<int32_t>(c_iss + 32),
                                    static_cast<int32_t>(iss + 32)})
                           : 0;
        out["__ZTISt19basic_istringstreamIcSt11char_traitsIcESaIcEE"] = ti_iss;
        out["__ZTISt19basic_ostringstreamIcSt11char_traitsIcESaIcEE"] = ti_oss;
    }
    // The file streams. Their objects are shadowed by a host FILE* -- see the
    // constructors in LibcBridge::call -- so these tables are what an inlined
    // constructor or destructor stores and hands on, not what this side's own
    // constructors write.
    const uint32_t ti_filebuf = typeInfo("St13basic_filebufIcSt11char_traitsIcEE");
    const uint32_t ti_ifstream = typeInfo("St14basic_ifstreamIcSt11char_traitsIcEE");
    const uint32_t ti_ofstream = typeInfo("St14basic_ofstreamIcSt11char_traitsIcEE");
    const uint32_t ti_fstream = typeInfo("St13basic_fstreamIcSt11char_traitsIcEE");
    out["__ZTISt13basic_filebufIcSt11char_traitsIcEE"] = ti_filebuf;
    out["__ZTISt14basic_ifstreamIcSt11char_traitsIcEE"] = ti_ifstream;
    out["__ZTISt14basic_ofstreamIcSt11char_traitsIcEE"] = ti_ofstream;
    out["__ZTISt13basic_fstreamIcSt11char_traitsIcEE"] = ti_fstream;
    // The filebuf is 516 bytes of members and 520 of object: its mbstate_t
    // members hold a long long, so it is aligned to eight, and so is where it
    // sits -- at 8 in an ofstream as well as an ifstream, after the vptr and a
    // pad, and at 16 in an fstream. Measured off a guest that keeps an
    // ofstream as a member: it reaches the filebuf 8 into the stream and its
    // __basic_file 84 in, and keeps the next member 664 bytes on: 8 + 520 +
    // basic_ios's 136.
    // And the filebuf is 516 bytes and four-aligned under gcc 4.2, which puts
    // basic_ios four bytes sooner in every file stream; see kFileStreamIos.
    const bool gcc_streams = fileStreamLayout(objc) == 1;
    const int32_t file_filebuf = gcc_streams ? 516 : 520;
    overStream("St14basic_ifstreamIcSt11char_traitsIcEE", ti_ifstream, 8 + file_filebuf, true,
               "__ZTVSt14basic_ifstreamIcSt11char_traitsIcEE",
               "__ZTCSt14basic_ifstreamIcSt11char_traitsIcEE0_Si",
               "__ZTTSt14basic_ifstreamIcSt11char_traitsIcEE");
    overStream("St14basic_ofstreamIcSt11char_traitsIcEE", ti_ofstream, 8 + file_filebuf, false,
               "__ZTVSt14basic_ofstreamIcSt11char_traitsIcEE",
               "__ZTCSt14basic_ofstreamIcSt11char_traitsIcEE0_So",
               "__ZTTSt14basic_ofstreamIcSt11char_traitsIcEE");
    overIostream("St13basic_fstreamIcSt11char_traitsIcEE", ti_fstream,
                 (gcc_streams ? 12 : 16) + file_filebuf,
                 "__ZTVSt13basic_fstreamIcSt11char_traitsIcEE",
                 "__ZTTSt13basic_fstreamIcSt11char_traitsIcEE");
    // basic_filebuf's own table: the fourteen streambuf slots, with the eleven
    // it overrides named as its own and uflow left to the base, which is the
    // one <fstream> does not redeclare.
    out["__ZTVSt13basic_filebufIcSt11char_traitsIcEE"] = table({
        0, static_cast<int32_t>(ti_filebuf),
        "__ZNSt13basic_filebufIcSt11char_traitsIcEED1Ev",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEED0Ev",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE5imbueERKSt6locale",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE6setbufEPci",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE4syncEv",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE9showmanycEv",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE6xsgetnEPci",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE9underflowEv",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE5uflowEv",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE9pbackfailEi",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE6xsputnEPKci",
        "__ZNSt13basic_filebufIcSt11char_traitsIcEE8overflowEi",
    });
    // <strstream>, which guests still use: a strstreambuf of 44 bytes --
    // the streambuf, the two allocation hooks and three flags -- inside an
    // ostrstream and a strstream. Its virtuals are the streambuf's own names
    // with strstreambuf's spelling where <strstream> overrides them.
    const uint32_t ti_strstreambuf = typeInfo("St12strstreambuf");
    const uint32_t ti_ostrstream = typeInfo("St10ostrstream");
    const uint32_t ti_strstream = typeInfo("St9strstream");
    out["__ZTISt12strstreambuf"] = ti_strstreambuf;
    out["__ZTISt10ostrstream"] = ti_ostrstream;
    out["__ZTISt9strstream"] = ti_strstream;
    out["__ZTVSt12strstreambuf"] = table({
        0, static_cast<int32_t>(ti_strstreambuf),
        "__ZNSt12strstreambufD1Ev", "__ZNSt12strstreambufD0Ev",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE5imbueERKSt6locale",
        "__ZNSt12strstreambuf6setbufEPci",
        "__ZNSt12strstreambuf7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode",
        "__ZNSt12strstreambuf7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE4syncEv",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE9showmanycEv",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsgetnEPci",
        "__ZNSt12strstreambuf9underflowEv",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE5uflowEv",
        "__ZNSt12strstreambuf9pbackfailEi",
        "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsputnEPKci",
        "__ZNSt12strstreambuf8overflowEi",
    });
    overStream("St10ostrstream", ti_ostrstream, 4 + 44, false, "__ZTVSt10ostrstream",
               "__ZTCSt10ostrstream0_So", "__ZTTSt10ostrstream");
    overIostream("St9strstream", ti_strstream, 12 + 44, "__ZTVSt9strstream",
                 "__ZTTSt9strstream");
    // And the istrstream over a caller's string: basic_istream's vptr and
    // _M_gcount, then the strstreambuf, so basic_ios is 52 in.
    {
        const uint32_t ti_istrstream = typeInfo("St10istrstream");
        out["__ZTISt10istrstream"] = ti_istrstream;
        overStream("St10istrstream", ti_istrstream, 8 + 44, true, "__ZTVSt10istrstream",
                   "__ZTCSt10istrstream0_Si", "__ZTTSt10istrstream");
    }
    // ---- the wide streams' tables
    //
    // The narrow ones' shapes over wchar_t, built for the same reason: an
    // inlined constructor stores them. Eight apps of the 1,346 import a wide
    // VTT or vtable -- wistringstream's, wstringstream's, wstringbuf's and
    // wostringstream's among them. Every slot is a trap
    // LibcBridge::wideIostream answers; see there for the objects these
    // describe.
    {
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
        std::deque<std::string> names;
        auto keep = [&](const std::string& s) { names.push_back(s); return names.back().c_str(); };
        auto ti = [&](const std::string& c) {
            const uint32_t t = typeInfo(c.c_str());
            out["__ZTI" + c] = t;
            return static_cast<int32_t>(t);
        };
        const int32_t ti_sb = ti(kSB), ti_strb = ti(kSTRB), ti_fb = ti(kFB), ti_wios = ti(kIOS);
        const int32_t ti_is = ti(kIS), ti_os = ti(kOS), ti_iost = ti(kIOST);
        const int32_t ti_iss = ti(kISS), ti_oss = ti(kOSS), ti_ss = ti(kSS);
        static const std::string kFS = "St13basic_fstreamIwSt11char_traitsIwEE";
        const int32_t ti_ifs = ti(kIFS), ti_ofs = ti(kOFS), ti_fs = ti(kFS);
        // A streambuf's fourteen, with the members a class overrides spelled
        // as its own: a stringbuf overrides seven, a filebuf eleven.
        auto bufTable = [&](const std::string& c, int32_t t, bool string, bool file) {
            const std::string B = "__ZN" + kSB, C = "__ZN" + c;
            const std::string& s = (string || file) ? C : B;
            const std::string& f = file ? C : B;
            return table({
                0, t, keep(C + "D1Ev"), keep(C + "D0Ev"),
                keep(f + "5imbueERKSt6locale"), keep(s + "6setbufEPwi"),
                keep(s + "7seekoffExSt12_Ios_SeekdirSt13_Ios_Openmode"),
                keep(s + "7seekposESt4fposI11__mbstate_tESt13_Ios_Openmode"),
                keep(f + "4syncEv"), keep(s + "9showmanycEv"), keep(f + "6xsgetnEPwi"),
                keep(s + "9underflowEv"), keep(B + "5uflowEv"), keep(s + "9pbackfailEi"),
                keep(f + "6xsputnEPKwi"), keep(s + "8overflowEi"),
            });
        };
        out["__ZTV" + kSB] = bufTable(kSB, ti_sb, false, false);
        out["__ZTV" + kSTRB] = bufTable(kSTRB, ti_strb, true, false);
        out["__ZTV" + kFB] = bufTable(kFB, ti_fb, false, true);
        out["__ZTV" + kIOS] = table({
            0, ti_wios, keep("__ZN" + kIOS + "D1Ev"), keep("__ZN" + kIOS + "D0Ev"),
        });
        // A class over one of the two halves: its own two sub-tables, the
        // base's construction table, and the four-entry VTT.
        auto pair = [&](const std::string& c, int32_t t, int32_t vb) {
            return table({
                vb, 0, t, keep("__ZN" + c + "D1Ev"), keep("__ZN" + c + "D0Ev"),
                -vb, -vb, t, keep("__ZTv0_n12_N" + c + "D1Ev"), keep("__ZTv0_n12_N" + c + "D0Ev"),
            });
        };
        auto triple = [&](const std::string& c, int32_t t, int32_t vb) {
            return table({
                vb, 0, t, keep("__ZN" + c + "D1Ev"), keep("__ZN" + c + "D0Ev"),
                vb - 8, -8, t, keep("__ZThn8_N" + c + "D1Ev"), keep("__ZThn8_N" + c + "D0Ev"),
                -vb, -vb, t, keep("__ZTv0_n12_N" + c + "D1Ev"), keep("__ZTv0_n12_N" + c + "D0Ev"),
            });
        };
        auto vtt = [&](std::initializer_list<uint32_t> words) -> uint32_t {
            for (uint32_t w : words)
                if (w < 64) return 0;  // a table that failed to build
            const uint32_t at = heap_.alloc(static_cast<uint32_t>(words.size()) * 4);
            if (!at) return 0;
            uint32_t i = 0;
            for (uint32_t w : words) memory.write<uint32_t>(at + 4 * i++, w);
            return at;
        };
        auto overHalf = [&](const std::string& c, int32_t t, int32_t vb, bool istream) {
            const uint32_t vt = pair(c, t, vb);
            const uint32_t cv = pair(istream ? kIS : kOS, istream ? ti_is : ti_os, vb);
            out["__ZTV" + c] = vt;
            out["__ZTT" + c] = vtt({vt + 12, cv + 12, cv + 32, vt + 32});
        };
        auto overBoth = [&](const std::string& c, int32_t t, int32_t vb) {
            const uint32_t vt = triple(c, t, vb);
            const uint32_t c_ios = triple(kIOST, ti_iost, vb);
            const uint32_t c_is = pair(kIS, ti_is, vb);
            const uint32_t c_os = pair(kOS, ti_os, vb - 8);
            out["__ZTV" + c] = vt;
            out["__ZTT" + c] = vtt({vt + 12, c_ios + 12, c_is + 12, c_is + 32, c_os + 12,
                                    c_os + 32, c_ios + 52, c_ios + 32, vt + 52, vt + 32});
        };
        // The three bases, standing alone.
        {
            const uint32_t is = pair(kIS, ti_is, 8), os = pair(kOS, ti_os, 4);
            out["__ZTV" + kIS] = is;
            out["__ZTT" + kIS] = vtt({is + 12, is + 32});
            out["__ZTV" + kOS] = os;
            out["__ZTT" + kOS] = vtt({os + 12, os + 32});
            const uint32_t iost = triple(kIOST, ti_iost, 12);
            const uint32_t c_is = pair(kIS, ti_is, 12), c_os = pair(kOS, ti_os, 4);
            out["__ZTV" + kIOST] = iost;
            out["__ZTT" + kIOST] = vtt({iost + 12, c_is + 12, c_is + 32, c_os + 12, c_os + 32,
                                        iost + 52, iost + 32});
        }
        overHalf(kISS, ti_iss, 48, true);
        overHalf(kOSS, ti_oss, 44, false);
        overBoth(kSS, ti_ss, 52);
        // The file streams, at both places a compiler puts their basic_ios:
        // the filebuf is eight bytes in and 516 long either way, and gcc 4.2
        // starts basic_ios straight after it where clang aligns it to eight.
        // See kFileStreamIos and fileStreamLayout.
        for (int32_t vb : {static_cast<int32_t>(kFileStreamIosGcc), static_cast<int32_t>(kFileStreamIos)}) {
            out["ios32 wifstream " + std::to_string(vb)] = pair(kIFS, ti_ifs, vb);
            out["ios32 wofstream " + std::to_string(vb)] = pair(kOFS, ti_ofs, vb);
        }
        // And an fstream's, which is an iostream's three sub-tables: its
        // filebuf is twelve or sixteen in, so basic_ios is at 528 or 536.
        for (int32_t vb : {528, 536}) out["ios32 wfstream " + std::to_string(vb)] = triple(kFS, ti_fs, vb);
    }

    // ---- libstdc++'s locale: one classic _Impl and the facets in it
    //
    // A locale is a single word, and until now that word was always zero --
    // "the one locale there is". That stops being enough the moment a guest
    // makes a locale of its own, because GCC 4.2 builds one inline:
    // locale(const locale&, Facet*) is a template, and a guest's copy of it is
    // `operator new(0x14)`, `_Impl(*other._M_impl, 1)`,
    // `_M_install_facet(&Facet::id, f)`, and then a `delete[]` of
    // `_M_impl->_M_names[0]` read at +0x10 -- which is Boost.Filesystem
    // installing its UTF-8 codecvt. So the word has to be able to point at a
    // real _Impl: a refcount, the facet array and its size, the cache array,
    // and the category names, five words in that order. Zero still means the
    // classic locale everywhere this side reads one, so the objects other shims
    // build with a null locale keep meaning what they meant.
    //
    // The facets are the four a guest has been seen to ask for, each laid out
    // the way the guest's inlined half of it reads it. ctype<char> is the one
    // with a measured layout: a guest's inlined widen() reads _M_widen_ok at
    // +0x1c and _M_widen[' '] at +0x3d and calls slot 6 when it is not set; its
    // inlined is() reads _M_table at +0x18 and, finding it null, indexes
    // _DefaultRuneLocale.__runetype at +0x34 itself; its toupper and tolower
    // are slots 2 and 4. So the widen cache is filled with the identity and
    // marked done, the narrow one likewise, and the table left null so that
    // is() asks the same runetype isalpha does.
    {
        const uint32_t ti_facet_ctype = typeInfo("St5ctypeIcE");
        const uint32_t ti_facet_wctype = typeInfo("St5ctypeIwE");
        const uint32_t ti_facet_numpunct = typeInfo("St8numpunctIcE");
        const uint32_t ti_facet_wcodecvt = typeInfo("St7codecvtIwc11__mbstate_tE");
        out["__ZTISt5ctypeIcE"] = ti_facet_ctype;
        out["__ZTISt5ctypeIwE"] = ti_facet_wctype;
        out["__ZTISt8numpunctIcE"] = ti_facet_numpunct;
        out["__ZTISt7codecvtIwc11__mbstate_tE"] = ti_facet_wcodecvt;
        const uint32_t ctype_vt = table({
            0, static_cast<int32_t>(ti_facet_ctype),
            "__ZNSt5ctypeIcED1Ev", "__ZNSt5ctypeIcED0Ev",
            "__ZNKSt5ctypeIcE10do_toupperEc", "__ZNKSt5ctypeIcE10do_toupperEPcPKc",
            "__ZNKSt5ctypeIcE10do_tolowerEc", "__ZNKSt5ctypeIcE10do_tolowerEPcPKc",
            "__ZNKSt5ctypeIcE8do_widenEc", "__ZNKSt5ctypeIcE8do_widenEPKcS2_Pc",
            "__ZNKSt5ctypeIcE9do_narrowEcc", "__ZNKSt5ctypeIcE9do_narrowEPKcS2_cPc",
        });
        // __ctype_abstract_base<wchar_t>'s twelve, in <bits/locale_facets.h>'s
        // order: is, is over a range, scan_is, scan_not, toupper twice,
        // tolower twice, widen twice, narrow twice.
        const uint32_t wctype_vt = table({
            0, static_cast<int32_t>(ti_facet_wctype),
            "__ZNSt5ctypeIwED1Ev", "__ZNSt5ctypeIwED0Ev",
            "__ZNKSt5ctypeIwE5do_isEtw", "__ZNKSt5ctypeIwE5do_isEPKwS2_Pt",
            "__ZNKSt5ctypeIwE10do_scan_isEtPKwS2_", "__ZNKSt5ctypeIwE11do_scan_notEtPKwS2_",
            "__ZNKSt5ctypeIwE10do_toupperEw", "__ZNKSt5ctypeIwE10do_toupperEPwPKw",
            "__ZNKSt5ctypeIwE10do_tolowerEw", "__ZNKSt5ctypeIwE10do_tolowerEPwPKw",
            "__ZNKSt5ctypeIwE8do_widenEc", "__ZNKSt5ctypeIwE8do_widenEPKcS2_Pw",
            "__ZNKSt5ctypeIwE9do_narrowEwc", "__ZNKSt5ctypeIwE9do_narrowEPKwS2_cPc",
        });
        const uint32_t numpunct_vt = table({
            0, static_cast<int32_t>(ti_facet_numpunct),
            "__ZNSt8numpunctIcED1Ev", "__ZNSt8numpunctIcED0Ev",
            "__ZNKSt8numpunctIcE16do_decimal_pointEv", "__ZNKSt8numpunctIcE16do_thousands_sepEv",
            "__ZNKSt8numpunctIcE11do_groupingEv", "__ZNKSt8numpunctIcE11do_truenameEv",
            "__ZNKSt8numpunctIcE12do_falsenameEv",
        });
        // __codecvt_abstract_base's seven, in declaration order: out, unshift,
        // in, encoding, always_noconv, length, max_length.
        const uint32_t wcodecvt_vt = table({
            0, static_cast<int32_t>(ti_facet_wcodecvt),
            "__ZNSt7codecvtIwc11__mbstate_tED1Ev", "__ZNSt7codecvtIwc11__mbstate_tED0Ev",
            "__ZNKSt7codecvtIwc11__mbstate_tE6do_outERS0_PKwS4_RS4_PcS6_RS6_",
            "__ZNKSt7codecvtIwc11__mbstate_tE10do_unshiftERS0_PcS3_RS3_",
            "__ZNKSt7codecvtIwc11__mbstate_tE5do_inERS0_PKcS4_RS4_PwS6_RS6_",
            "__ZNKSt7codecvtIwc11__mbstate_tE11do_encodingEv",
            "__ZNKSt7codecvtIwc11__mbstate_tE16do_always_noconvEv",
            "__ZNKSt7codecvtIwc11__mbstate_tE9do_lengthERS0_PKcS4_m",
            "__ZNKSt7codecvtIwc11__mbstate_tE13do_max_lengthEv",
        });
        out["__ZTVSt5ctypeIcE"] = ctype_vt;
        out["__ZTVSt5ctypeIwE"] = wctype_vt;
        out["__ZTVSt8numpunctIcE"] = numpunct_vt;
        out["__ZTVSt7codecvtIwc11__mbstate_tE"] = wcodecvt_vt;
        // numpunct<wchar_t>, the same five members over wide characters. Guests
        // use_facet it for their number formatting.
        const uint32_t ti_facet_wnumpunct = typeInfo("St8numpunctIwE");
        out["__ZTISt8numpunctIwE"] = ti_facet_wnumpunct;
        const uint32_t wnumpunct_vt = table({
            0, static_cast<int32_t>(ti_facet_wnumpunct),
            "__ZNSt8numpunctIwED1Ev", "__ZNSt8numpunctIwED0Ev",
            "__ZNKSt8numpunctIwE16do_decimal_pointEv", "__ZNKSt8numpunctIwE16do_thousands_sepEv",
            "__ZNKSt8numpunctIwE11do_groupingEv", "__ZNKSt8numpunctIwE11do_truenameEv",
            "__ZNKSt8numpunctIwE12do_falsenameEv",
        });
        out["__ZTVSt8numpunctIwE"] = wnumpunct_vt;
        // collate<char>: comparison, transformation and hash, over the C
        // locale's byte order. A guest asks use_facet for it.
        const uint32_t ti_facet_collate = typeInfo("St7collateIcE");
        out["__ZTISt7collateIcE"] = ti_facet_collate;
        const uint32_t collate_vt = table({
            0, static_cast<int32_t>(ti_facet_collate),
            "__ZNSt7collateIcED1Ev", "__ZNSt7collateIcED0Ev",
            "__ZNKSt7collateIcE10do_compareEPKcS2_S2_S2_",
            "__ZNKSt7collateIcE12do_transformEPKcS2_",
            "__ZNKSt7collateIcE7do_hashEPKcS2_",
        });
        out["__ZTVSt7collateIcE"] = collate_vt;
        // messages<char>, with no catalogue anywhere: open answers -1, get the
        // default it was handed, close nothing. Boost.Regex's cpp_regex_traits
        // asks use_facet for it with no has_facet first -- inlined, so a
        // classic locale without one is a bad_cast inside basic_regex's
        // constructor -- and opens a catalogue only when one has been named.
        const uint32_t ti_facet_messages = typeInfo("St8messagesIcE");
        out["__ZTISt8messagesIcE"] = ti_facet_messages;
        const uint32_t messages_vt = table({
            0, static_cast<int32_t>(ti_facet_messages),
            "__ZNSt8messagesIcED1Ev", "__ZNSt8messagesIcED0Ev",
            "__ZNKSt8messagesIcE7do_openERKSsRKSt6locale",
            "__ZNKSt8messagesIcE6do_getEiiiRKSs",
            "__ZNKSt8messagesIcE8do_closeEi",
        });
        out["__ZTVSt8messagesIcE"] = messages_vt;
        // And codecvt<char, char, mbstate_t>, the one that converts nothing,
        // in the same seven. A guest that derives a facet of its own from it
        // calls its base constructor, and every virtual it does not override is
        // one of these.
        const uint32_t ti_facet_ccodecvt = typeInfo("St7codecvtIcc11__mbstate_tE");
        out["__ZTISt7codecvtIcc11__mbstate_tE"] = ti_facet_ccodecvt;
        out["__ZTVSt7codecvtIcc11__mbstate_tE"] = table({
            0, static_cast<int32_t>(ti_facet_ccodecvt),
            "__ZNSt7codecvtIcc11__mbstate_tED1Ev", "__ZNSt7codecvtIcc11__mbstate_tED0Ev",
            "__ZNKSt7codecvtIcc11__mbstate_tE6do_outERS0_PKcS4_RS4_PcS6_RS6_",
            "__ZNKSt7codecvtIcc11__mbstate_tE10do_unshiftERS0_PcS3_RS3_",
            "__ZNKSt7codecvtIcc11__mbstate_tE5do_inERS0_PKcS4_RS4_PcS6_RS6_",
            "__ZNKSt7codecvtIcc11__mbstate_tE11do_encodingEv",
            "__ZNKSt7codecvtIcc11__mbstate_tE16do_always_noconvEv",
            "__ZNKSt7codecvtIcc11__mbstate_tE9do_lengthERS0_PKcS4_m",
            "__ZNKSt7codecvtIcc11__mbstate_tE13do_max_lengthEv",
        });
        // A facet's refcount is the second word. These are never released --
        // a use_facet hands back a reference and takes none -- so the count is
        // set high enough that no guest's add-and-remove ever reaches zero.
        constexpr uint32_t kForever = 0x40000000u;
        auto facet = [&](uint32_t vt, uint32_t size) -> uint32_t {
            const uint32_t at = vt ? heap_.alloc(size) : 0;
            if (!at) return 0;
            memset(memory.host(at), 0, size);
            memory.write<uint32_t>(at, vt + 8);
            memory.write<uint32_t>(at + 4, kForever);
            return at;
        };
        // ctype<char>: _M_c_locale_ctype, _M_del, _M_toupper, _M_tolower,
        // _M_table, _M_widen_ok, _M_widen[256], _M_narrow[256], _M_narrow_ok.
        if (const uint32_t f = facet(ctype_vt, 544)) {
            memory.write<uint8_t>(f + 28, 1);
            for (uint32_t c = 0; c < 256; ++c) {
                memory.write<uint8_t>(f + 29 + c, static_cast<uint8_t>(c));
                memory.write<uint8_t>(f + 285 + c, static_cast<uint8_t>(c));
            }
            memory.write<uint8_t>(f + 541, 1);
            out["ios32 std::ctype<char>"] = f;
        }
        // ctype<wchar_t> is all virtuals from the guest's side -- every one of
        // __ctype_abstract_base's inline members dispatches -- so the object
        // is the facet header and the size of the real thing behind it.
        if (const uint32_t f = facet(wctype_vt, 1172)) out["ios32 std::ctype<wchar_t>"] = f;
        // numpunct<char>: the facet header and _M_data, a __numpunct_cache
        // that an inlined num_put or num_get reads the punctuation out of
        // directly. Filled as the classic locale's: no grouping, "true" and
        // "false", '.' and ','.
        if (const uint32_t f = facet(numpunct_vt, 12)) {
            // 104 bytes: _M_atoms_in's 26 characters end at 100, and
            // _M_allocated and its padding follow.
            constexpr uint32_t kCache = 104;
            const uint32_t cache = heap_.alloc(kCache);
            const uint32_t strs = heap_.alloc(16);
            if (cache && strs) {
                memset(memory.host(cache), 0, kCache);
                memcpy(memory.host(strs), "\0true\0false\0\0\0\0", 16);
                memory.write<uint32_t>(cache + 4, kForever);
                memory.write<uint32_t>(cache + 8, strs);       // _M_grouping, ""
                memory.write<uint32_t>(cache + 12, 0);         // _M_grouping_size
                memory.write<uint8_t>(cache + 16, 0);          // _M_use_grouping
                memory.write<uint32_t>(cache + 20, strs + 1);  // _M_truename
                memory.write<uint32_t>(cache + 24, 4);
                memory.write<uint32_t>(cache + 28, strs + 6);  // _M_falsename
                memory.write<uint32_t>(cache + 32, 5);
                memory.write<uint8_t>(cache + 36, '.');
                memory.write<uint8_t>(cache + 37, ',');
                memcpy(memory.host(cache + 38), "-+xX0123456789abcdef0123456789ABCDEF", 36);
                memcpy(memory.host(cache + 74), "-+xX0123456789abcdefABCDEF", 26);
                memory.write<uint32_t>(f + 8, cache);
            }
            out["ios32 std::numpunct<char>"] = f;
        }
        // numpunct<wchar_t>: the header and its __numpunct_cache<wchar_t>,
        // whose members are the narrow cache's with the characters widened --
        // the names and the two punctuation characters four bytes each, the
        // atoms arrays four bytes a character -- 296 bytes in all.
        if (const uint32_t f = facet(wnumpunct_vt, 12)) {
            const uint32_t cache = heap_.alloc(296);
            const uint32_t names = heap_.alloc(4 * 11 + 4);
            if (cache && names) {
                memset(memory.host(cache), 0, 296);
                const char* const words = "true\0false\0";
                for (uint32_t i = 0; i < 11; ++i)
                    memory.write<uint32_t>(names + 4 * i, static_cast<uint8_t>(words[i]));
                memory.write<uint32_t>(names + 44, 0);  // the grouping, "" in one narrow byte
                memory.write<uint32_t>(cache + 4, kForever);
                memory.write<uint32_t>(cache + 8, names + 44);  // _M_grouping
                memory.write<uint32_t>(cache + 20, names);      // _M_truename
                memory.write<uint32_t>(cache + 24, 4);
                memory.write<uint32_t>(cache + 28, names + 20); // _M_falsename
                memory.write<uint32_t>(cache + 32, 5);
                memory.write<uint32_t>(cache + 36, '.');
                memory.write<uint32_t>(cache + 40, ',');
                const char* const out_atoms = "-+xX0123456789abcdef0123456789ABCDEF";
                const char* const in_atoms = "-+xX0123456789abcdefABCDEF";
                for (uint32_t i = 0; i < 36; ++i)
                    memory.write<uint32_t>(cache + 44 + 4 * i, static_cast<uint8_t>(out_atoms[i]));
                for (uint32_t i = 0; i < 26; ++i)
                    memory.write<uint32_t>(cache + 188 + 4 * i, static_cast<uint8_t>(in_atoms[i]));
                memory.write<uint32_t>(f + 8, cache);
            }
            out["ios32 std::numpunct<wchar_t>"] = f;
        }
        // collate<char>: the header and _M_c_locale_collate.
        if (const uint32_t f = facet(collate_vt, 12)) out["ios32 std::collate<char>"] = f;
        // messages<char>: the header, _M_c_locale_messages and _M_name_messages.
        if (const uint32_t f = facet(messages_vt, 16)) out["ios32 std::messages<char>"] = f;
        // codecvt<wchar_t, char, mbstate_t>: the header and _M_c_locale_codecvt.
        if (const uint32_t f = facet(wcodecvt_vt, 12)) out["ios32 std::codecvt<wchar_t>"] = f;
        // The ids. Each is one word, _M_index, which _M_id fills in the first
        // time it is asked -- for these, the moment the classic _Impl below is
        // built, so that their slots are the first four.
        for (const char* id : {"__ZNSt5ctypeIcE2idE", "__ZNSt8numpunctIcE2idE",
                               "__ZNSt7codecvtIwc11__mbstate_tE2idE", "__ZNSt5ctypeIwE2idE",
                               "__ZNSt7codecvtIcc11__mbstate_tE2idE", "__ZNSt8numpunctIwE2idE",
                               "__ZNSt7collateIcE2idE", "__ZNSt8messagesIcE2idE"}) {
            if (const uint32_t cell = heap_.alloc(4)) {
                memory.write<uint32_t>(cell, 0);
                out[id] = cell;
            }
        }
        // ios_base's static const members, which have addresses: each its
        // flag's own value in <bits/ios_base.h>'s order. A guest that passes
        // one by reference -- ios_base::fixed to a setf, ios_base::trunc to
        // an open -- imports the symbol rather than folding the constant.
        static const std::pair<const char*, uint32_t> kIosConstants[] = {
            {"__ZNSt8ios_base9boolalphaE", 0x1}, {"__ZNSt8ios_base3decE", 0x2},
            {"__ZNSt8ios_base5fixedE", 0x4}, {"__ZNSt8ios_base3hexE", 0x8},
            {"__ZNSt8ios_base8internalE", 0x10}, {"__ZNSt8ios_base4leftE", 0x20},
            {"__ZNSt8ios_base3octE", 0x40}, {"__ZNSt8ios_base5rightE", 0x80},
            {"__ZNSt8ios_base10scientificE", 0x100}, {"__ZNSt8ios_base8showbaseE", 0x200},
            {"__ZNSt8ios_base9showpointE", 0x400}, {"__ZNSt8ios_base7showposE", 0x800},
            {"__ZNSt8ios_base6skipwsE", 0x1000}, {"__ZNSt8ios_base7unitbufE", 0x2000},
            {"__ZNSt8ios_base9uppercaseE", 0x4000}, {"__ZNSt8ios_base11adjustfieldE", 0xB0},
            {"__ZNSt8ios_base9basefieldE", 0x4A}, {"__ZNSt8ios_base10floatfieldE", 0x104},
            {"__ZNSt8ios_base6badbitE", 0x1}, {"__ZNSt8ios_base6eofbitE", 0x2},
            {"__ZNSt8ios_base7failbitE", 0x4}, {"__ZNSt8ios_base7goodbitE", 0x0},
            {"__ZNSt8ios_base3appE", 0x1}, {"__ZNSt8ios_base3ateE", 0x2},
            {"__ZNSt8ios_base6binaryE", 0x4}, {"__ZNSt8ios_base2inE", 0x8},
            {"__ZNSt8ios_base3outE", 0x10}, {"__ZNSt8ios_base5truncE", 0x20},
            {"__ZNSt8ios_base3begE", 0x0}, {"__ZNSt8ios_base3curE", 0x1},
            {"__ZNSt8ios_base3endE", 0x2},
        };
        for (const auto& [name, value] : kIosConstants) {
            if (const uint32_t cell = heap_.alloc(4)) {
                memory.write<uint32_t>(cell, value);
                out[name] = cell;
            }
        }
    }

    // ---- and libc++'s, which is a second library and not a second spelling
    //
    // Three staged apps link /usr/lib/libc++.1.dylib rather than libstdc++.
    // iOS still ships that library, but only in the architectures a 32-bit
    // guest is not, so the same reasoning applies -- every table it names is
    // this side's to supply.
    //
    // Where each number below comes from. A guest that instantiates
    // basic_stringbuf, basic_ostringstream and basic_stringstream in its own
    // image has the linker write their vtables, their construction vtables and
    // their VTT into __DATA and leave every slot the classes did *not* override
    // as a bind naming the libc++ member that fills it. That is the strongest
    // possible reading of a virtual order: not a declaration, but the linker's
    // own record of which member goes in which slot.
    //
    //   * The address points. The tables are stripped of their symbols, so
    //     each is found by its type_info: the word that holds
    //     __ZTINSt3__115basic_stringbufI...E's address is a table's type_info
    //     slot and the word after it its address point -- two words in, the
    //     same as libstdc++'s. For the streams,
    //     which have a virtual base, the sub-tables are five words each and
    //     the address points are 12, 32 and (for a three-sub-table iostream)
    //     52 bytes in. Also the same as libstdc++'s.
    //
    //   * basic_streambuf<char>'s fourteen virtuals. Read twice. The
    //     stringbuf table leaves slots 2, 3, 6, 7, 8, 10 and 12
    //     as binds naming imbue, setbuf, sync, showmanyc, xsgetn, uflow and
    //     xsputn; realm::util::File::Streambuf's table leaves
    //     2, 3, 4, 7, 8, 9, 10, 11 and 12 as binds naming imbue, setbuf,
    //     seekoff, showmanyc, xsgetn, underflow, uflow, pbackfail and xsputn.
    //     Between them every slot but 5 is named, and 5 is the only member of
    //     the fourteen neither names: seekpos. The order that leaves is
    //     libstdc++'s exactly -- both libraries put <streambuf>'s virtuals in
    //     the order the standard declares them.
    //
    //   * The virtual-base offsets. 56 for an ostringstream and 64 for a
    //     stringstream, out of the tables' own first words; 4 for a
    //     standalone basic_ostream, out of a guest's own inlined constructor,
    //     which takes `this + 4` as the basic_ios it hands to
    //     ios_base::init. The two stream numbers are also arithmetic over the
    //     field offsets read out of the guest's code -- a stringbuf is 52 bytes
    //     and sits 4 into an ostringstream and 12 into a stringstream -- so
    //     each of them is two independent readings agreeing.
    const uint32_t ti_cxx_streambuf =
        typeInfo("NSt3__115basic_streambufIcNS_11char_traitsIcEEEE");
    const uint32_t ti_cxx_istream =
        typeInfo("NSt3__113basic_istreamIcNS_11char_traitsIcEEEE");
    const uint32_t ti_cxx_ostream =
        typeInfo("NSt3__113basic_ostreamIcNS_11char_traitsIcEEEE");
    const uint32_t ti_cxx_iostream =
        typeInfo("NSt3__114basic_iostreamIcNS_11char_traitsIcEEEE");
    // The control block a shared_ptr carries. Its members are answered a few
    // hundred lines into LibcBridge::call; this is the record its own vtable's
    // second word names, and a guest reaches it through the vtable of every
    // __shared_ptr_emplace it defines.
    const uint32_t ti_cxx_weak_count =
        typeInfo("NSt3__119__shared_weak_countE");
    out["__ZTINSt3__119__shared_weak_countE"] = ti_cxx_weak_count;
    out["__ZTINSt3__115basic_streambufIcNS_11char_traitsIcEEEE"] = ti_cxx_streambuf;
    out["__ZTINSt3__113basic_istreamIcNS_11char_traitsIcEEEE"] = ti_cxx_istream;
    out["__ZTINSt3__113basic_ostreamIcNS_11char_traitsIcEEEE"] = ti_cxx_ostream;
    out["__ZTINSt3__114basic_iostreamIcNS_11char_traitsIcEEEE"] = ti_cxx_iostream;
    // The one libc++ vtable such a guest imports rather than defines, in the ten
    // words its own construction vtables are written in: virtual-base offset,
    // offset-to-top, type_info, ~T, ~T-delete, then the same five for the
    // virtual base with both offsets negated and the destructors reached
    // through the virtual-base thunks. 4 is where basic_ios starts inside a
    // standalone basic_ostream, and it is the number a guest's own inlined
    // constructor uses.
    out["__ZTVNSt3__113basic_ostreamIcNS_11char_traitsIcEEEE"] = table({
        4, 0, static_cast<int32_t>(ti_cxx_ostream),
        "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED1Ev",
        "__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED0Ev",
        -4, -4, static_cast<int32_t>(ti_cxx_ostream),
        "__ZTv0_n12_NSt3__113basic_ostreamIcNS_11char_traitsIcEEED1Ev",
        "__ZTv0_n12_NSt3__113basic_ostreamIcNS_11char_traitsIcEEED0Ev",
    });
    // std::__1::ctype<char>, which a stream reaches on its very first
    // insertion and cannot be talked out of.
    //
    // basic_ios::init leaves __fill_ as EOF, and the guest's own inlined
    // fill() answers that by widening a space: getloc(), use_facet(ctype::id),
    // and a call through the facet's *seventh* virtual slot. A guest's inlined
    // __put_character_sequence does exactly that -- `ldr r2, [r1, #0x1c]`,
    // `movs r1, #0x20`, `blx r2` -- and stores the answer as the stream's fill
    // character.
    //
    // So the facet is not optional and its seventh slot is not a guess: the
    // measurement says a guest calls slot 7 with one character and uses what
    // comes back as a character. In the C locale, which is the only locale
    // here, that is the identity. Every other slot is left as a trap naming
    // itself, so a guest that asks this facet anything else stops with a name
    // instead of being answered by invention.
    //
    // `id` is a data symbol these guests import, and its only use is as the
    // argument to use_facet -- so what it holds does not matter and its
    // address does. One cell, minted with the rest of the group so that the
    // shim and the bind loop are looking at the same address.
    const uint32_t ti_cxx_ctype = typeInfo("NSt3__15ctypeIcEE");
    const uint32_t ctype_vt = table({
        0, static_cast<int32_t>(ti_cxx_ctype),
        "__ZNSt3__15ctypeIcED1Ev", "__ZNSt3__15ctypeIcED0Ev",
        "__ZNSt3__15ctypeIcE16__on_zero_sharedEv",
        "__ZNKSt3__15ctypeIcE10do_toupperEc",
        "__ZNKSt3__15ctypeIcE10do_toupperEPcPKc",
        "__ZNKSt3__15ctypeIcE10do_tolowerEc",
        "__ZNKSt3__15ctypeIcE10do_tolowerEPcPKc",
        "__ZNKSt3__15ctypeIcE8do_widenEc",
        "__ZNKSt3__15ctypeIcE8do_widenEPKcS2_Pc",
        "__ZNKSt3__15ctypeIcE9do_narrowEcc",
        "__ZNKSt3__15ctypeIcE9do_narrowEPKcS2_cPc",
    });
    out["__ZTVNSt3__15ctypeIcEE"] = ctype_vt;
    // Eight bytes: a locale::id is a once_flag and the index __get fills in.
    if (const uint32_t id = heap_.alloc(8)) {
        memory.write<uint32_t>(id, 0);
        memory.write<uint32_t>(id + 4, 0);
        out["__ZNSt3__15ctypeIcE2idE"] = id;
    }
    // The facet object itself: the vptr, and the two owner counts a
    // locale::facet carries as a __shared_count. Nothing releases it -- a
    // use_facet hands back a reference and takes no ownership -- so the counts
    // stay where they are put.
    if (const uint32_t facet = ctype_vt ? heap_.alloc(16) : 0) {
        memset(memory.host(facet), 0, 16);
        memory.write<uint32_t>(facet, ctype_vt + 8);
        // Owners beyond any guest's add-and-release, as libstdc++'s get: a
        // use_facet takes no reference and nothing ever gives this one up.
        memory.write<uint32_t>(facet + 4, 0x40000000u);
        // __tab_, at +8, and __del_ after it. libc++'s is() and scan_is() are
        // inline and index the table with no null check -- `ldr r0, [facet,
        // #8]` and then the mask at 4 * c -- so a null one is a fault on the
        // first character asked about, and a guest trimming its configuration
        // file asks. The classic table on this platform is the C locale's
        // __runetype, 256 masks of four bytes, and the masks are the same
        // numbers on both sides; this one is a copy of the host's, as the
        // guest's _DefaultRuneLocale is when it imports one.
        if (const uint32_t tab = heap_.alloc(256 * 4)) {
            for (int i = 0; i < 256; ++i) {
                memory.write<uint32_t>(tab + i * 4,
                                    static_cast<uint32_t>(_DefaultRuneLocale.__runetype[i]));
            }
            memory.write<uint32_t>(facet + 8, tab);
        }
        out["ios32 std::__1::ctype<char>"] = facet;
    }

    // ---- the rest of libc++'s streams and locale, from the 191-app survey
    //
    // The vtable orders below are libc++'s, and libc++'s are ABI: they were
    // read off tables clang emitted for armv7 over the SDK's own <locale>,
    // <istream> and <system_error>, one class derived from each, so that every
    // slot the derived class did not override is named by the library member
    // that fills it. The mangled names that gives are the ones the old apps
    // import, letter for letter.
    const uint32_t ti_cxx_ios_base = typeInfo("NSt3__18ios_baseE");
    const uint32_t ti_cxx_basic_ios = typeInfo("NSt3__19basic_iosIcNS_11char_traitsIcEEEE");
    out["__ZTINSt3__18ios_baseE"] = ti_cxx_ios_base;
    out["__ZTINSt3__19basic_iosIcNS_11char_traitsIcEEEE"] = ti_cxx_basic_ios;
    // ios_base and basic_ios<char> have one virtual, the destructor, which an
    // inlined stream constructor stores while the virtual base is being built.
    out["__ZTVNSt3__18ios_baseE"] = table({
        0, static_cast<int32_t>(ti_cxx_ios_base),
        "__ZNSt3__18ios_baseD1Ev", "__ZNSt3__18ios_baseD0Ev",
    });
    out["__ZTVNSt3__19basic_iosIcNS_11char_traitsIcEEEE"] = table({
        0, static_cast<int32_t>(ti_cxx_basic_ios),
        "__ZNSt3__19basic_iosIcNS_11char_traitsIcEEED1Ev",
        "__ZNSt3__19basic_iosIcNS_11char_traitsIcEEED0Ev",
    });
    // A standalone basic_istream<char>: its vptr and __gc_, then basic_ios.
    out["__ZTVNSt3__113basic_istreamIcNS_11char_traitsIcEEEE"] = table({
        8, 0, static_cast<int32_t>(ti_cxx_istream),
        "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED1Ev",
        "__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED0Ev",
        -8, -8, static_cast<int32_t>(ti_cxx_istream),
        "__ZTv0_n12_NSt3__113basic_istreamIcNS_11char_traitsIcEEED1Ev",
        "__ZTv0_n12_NSt3__113basic_istreamIcNS_11char_traitsIcEEED0Ev",
    });
    // The wide streams' type_infos, which a guest's own wide stream classes
    // name as their bases, and a standalone wide ostream's table, which
    // std::wcout carries.
    out["__ZTINSt3__113basic_istreamIwNS_11char_traitsIwEEEE"] =
        typeInfo("NSt3__113basic_istreamIwNS_11char_traitsIwEEEE");
    out["__ZTINSt3__113basic_ostreamIwNS_11char_traitsIwEEEE"] =
        typeInfo("NSt3__113basic_ostreamIwNS_11char_traitsIwEEEE");
    out["__ZTINSt3__115basic_streambufIwNS_11char_traitsIwEEEE"] =
        typeInfo("NSt3__115basic_streambufIwNS_11char_traitsIwEEEE");
    {
        const int32_t ti_wos =
            static_cast<int32_t>(out["__ZTINSt3__113basic_ostreamIwNS_11char_traitsIwEEEE"]);
        out["__ZTVNSt3__113basic_ostreamIwNS_11char_traitsIwEEEE"] = table({
            4, 0, ti_wos,
            "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEED1Ev",
            "__ZNSt3__113basic_ostreamIwNS_11char_traitsIwEEED0Ev",
            -4, -4, ti_wos,
            "__ZTv0_n12_NSt3__113basic_ostreamIwNS_11char_traitsIwEEED1Ev",
            "__ZTv0_n12_NSt3__113basic_ostreamIwNS_11char_traitsIwEEED0Ev",
        });
    }
    // The buffer behind std::cout, std::cerr and std::wcout: a streambuf of
    // this side's whose put area stays empty, so every character reaches its
    // xsputn or overflow, and those go to the host's log a line at a time.
    // The names are libc++'s own __stdoutbuf, which is what the library
    // really puts there.
    for (const bool wide : {false, true}) {
        const char* cls = wide ? "__ZNSt3__111__stdoutbufIwE" : "__ZNSt3__111__stdoutbufIcE";
        const char* sb = wide ? "__ZNSt3__115basic_streambufIwNS_11char_traitsIwEEE"
                              : "__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE";
        std::deque<std::string> names;
        auto n = [&](const char* a, const char* b) {
            names.push_back(std::string(a) + b);
            return names.back().c_str();
        };
        const uint32_t vt = table({
            0, static_cast<int32_t>(wide ? out["__ZTINSt3__115basic_streambufIwNS_11char_traitsIwEEEE"]
                                         : ti_cxx_streambuf),
            n(cls, "D1Ev"), n(cls, "D0Ev"),
            n(sb, wide ? "5imbueERKNS_6localeE" : "5imbueERKNS_6localeE"),
            n(sb, wide ? "6setbufEPwi" : "6setbufEPci"),
            n(sb, "7seekoffExNS_8ios_base7seekdirEj"),
            n(sb, "7seekposENS_4fposI11__mbstate_tEEj"),
            n(cls, "4syncEv"),
            n(sb, "9showmanycEv"),
            n(sb, wide ? "6xsgetnEPwi" : "6xsgetnEPci"),
            n(sb, "9underflowEv"),
            n(sb, "5uflowEv"),
            n(sb, "9pbackfailEi"),
            n(cls, wide ? "6xsputnEPKwi" : "6xsputnEPKci"),
            n(cls, "8overflowEi"),
        });
        out[wide ? "ios32 std::__1::__stdoutbuf<wchar_t> vtable"
                 : "ios32 std::__1::__stdoutbuf<char> vtable"] = vt;
    }

    // The facets. Each is the facet header -- the vptr and __shared_owners_,
    // set beyond any count a guest could give back -- and whatever the class
    // keeps behind it; every virtual is a trap into libcxxLocale.
    {
        std::deque<std::string> names;
        auto own = [&](const std::string& s) {
            names.push_back(s);
            return names.back().c_str();
        };
        struct Facet {
            const char* key;      // "ios32 ..." name of the object
            const char* id;       // the id symbol
            const char* cls;      // mangled class, between __ZN[K] and the member
            const char* ti_name;  // type_info name
            uint32_t size;
            std::vector<const char*> virtuals;  // after ~T, ~T, __on_zero_shared
        };
        const std::vector<Facet> facets = {
            {"ios32 std::__1::codecvt<char>", "__ZNSt3__17codecvtIcc11__mbstate_tE2idE",
             "St3__17codecvtIcc11__mbstate_tE", "NSt3__17codecvtIcc11__mbstate_tEE", 8,
             {"6do_outERS1_PKcS5_RS5_PcS7_RS7_", "5do_inERS1_PKcS5_RS5_PcS7_RS7_",
              "10do_unshiftERS1_PcS4_RS4_", "11do_encodingEv", "16do_always_noconvEv",
              "9do_lengthERS1_PKcS5_m", "13do_max_lengthEv"}},
            {"ios32 std::__1::numpunct<char>", "__ZNSt3__18numpunctIcE2idE",
             "St3__18numpunctIcE", "NSt3__18numpunctIcEE", 24,
             {"16do_decimal_pointEv", "16do_thousands_sepEv", "11do_groupingEv",
              "11do_truenameEv", "12do_falsenameEv"}},
            {"ios32 std::__1::num_put<char>",
             "__ZNSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
             "St3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE",
             "NSt3__17num_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEEE", 8,
             {"6do_putES4_RNS_8ios_baseEcb", "6do_putES4_RNS_8ios_baseEcl",
              "6do_putES4_RNS_8ios_baseEcx", "6do_putES4_RNS_8ios_baseEcm",
              "6do_putES4_RNS_8ios_baseEcy", "6do_putES4_RNS_8ios_baseEcd",
              "6do_putES4_RNS_8ios_baseEce", "6do_putES4_RNS_8ios_baseEcPKv"}},
            {"ios32 std::__1::num_put<wchar_t>",
             "__ZNSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE2idE",
             "St3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEE",
             "NSt3__17num_putIwNS_19ostreambuf_iteratorIwNS_11char_traitsIwEEEEEE", 8,
             {"6do_putES4_RNS_8ios_baseEwb", "6do_putES4_RNS_8ios_baseEwl",
              "6do_putES4_RNS_8ios_baseEwx", "6do_putES4_RNS_8ios_baseEwm",
              "6do_putES4_RNS_8ios_baseEwy", "6do_putES4_RNS_8ios_baseEwd",
              "6do_putES4_RNS_8ios_baseEwe", "6do_putES4_RNS_8ios_baseEwPKv"}},
            {"ios32 std::__1::num_get<char>",
             "__ZNSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
             "St3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEE",
             "NSt3__17num_getIcNS_19istreambuf_iteratorIcNS_11char_traitsIcEEEEEE", 8,
             {"6do_getES4_S4_RNS_8ios_baseERjRb", "6do_getES4_S4_RNS_8ios_baseERjRl",
              "6do_getES4_S4_RNS_8ios_baseERjRx", "6do_getES4_S4_RNS_8ios_baseERjRt",
              "6do_getES4_S4_RNS_8ios_baseERjS8_", "6do_getES4_S4_RNS_8ios_baseERjRm",
              "6do_getES4_S4_RNS_8ios_baseERjRy", "6do_getES4_S4_RNS_8ios_baseERjRf",
              "6do_getES4_S4_RNS_8ios_baseERjRd", "6do_getES4_S4_RNS_8ios_baseERjRe",
              "6do_getES4_S4_RNS_8ios_baseERjRPv"}},
            {"ios32 std::__1::ctype<wchar_t>", "__ZNSt3__15ctypeIwE2idE", "St3__15ctypeIwE",
             "NSt3__15ctypeIwEE", 8,
             {"5do_isEjw", "5do_isEPKwS3_Pj", "10do_scan_isEjPKwS3_", "11do_scan_notEjPKwS3_",
              "10do_toupperEw", "10do_toupperEPwPKw", "10do_tolowerEw", "10do_tolowerEPwPKw",
              "8do_widenEc", "8do_widenEPKcS3_Pw", "9do_narrowEwc", "9do_narrowEPKwS3_cPc"}},
            {"ios32 std::__1::codecvt<wchar_t>", "__ZNSt3__17codecvtIwc11__mbstate_tE2idE",
             "St3__17codecvtIwc11__mbstate_tE", "NSt3__17codecvtIwc11__mbstate_tEE", 12,
             {"6do_outERS1_PKwS5_RS5_PcS7_RS7_", "5do_inERS1_PKcS5_RS5_PwS7_RS7_",
              "10do_unshiftERS1_PcS4_RS4_", "11do_encodingEv", "16do_always_noconvEv",
              "9do_lengthERS1_PKcS5_m", "13do_max_lengthEv"}},
            {"ios32 std::__1::collate<char>", "__ZNSt3__17collateIcE2idE", "St3__17collateIcE",
             "NSt3__17collateIcEE", 8,
             {"10do_compareEPKcS3_S3_S3_", "12do_transformEPKcS3_", "7do_hashEPKcS3_"}},
            {"ios32 std::__1::collate<wchar_t>", "__ZNSt3__17collateIwE2idE", "St3__17collateIwE",
             "NSt3__17collateIwEE", 8,
             {"10do_compareEPKwS3_S3_S3_", "12do_transformEPKwS3_", "7do_hashEPKwS3_"}},
            {"ios32 std::__1::time_put<char>",
             "__ZNSt3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE2idE",
             "St3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEE",
             "NSt3__18time_putIcNS_19ostreambuf_iteratorIcNS_11char_traitsIcEEEEEE", 16,
             {"6do_putES4_RNS_8ios_baseEcPK2tmcc"}},
        };
        for (const Facet& f : facets) {
            const uint32_t ti = typeInfo(f.ti_name);
            out[std::string("__ZTI") + f.ti_name] = ti;
            // The table: offset-to-top, type_info, the two destructors and
            // __on_zero_shared, then the class's own virtuals, which are const
            // members and so spelled __ZNK.
            const uint32_t n = 5 + static_cast<uint32_t>(f.virtuals.size());
            const uint32_t vt = heap_.alloc(n * 4);
            if (!vt) continue;
            memory.write<uint32_t>(vt, 0);
            memory.write<uint32_t>(vt + 4, ti);
            memory.write<uint32_t>(vt + 8, loader.trapForSymbol(own(std::string("__ZN") + f.cls + "D1Ev")));
            memory.write<uint32_t>(vt + 12, loader.trapForSymbol(own(std::string("__ZN") + f.cls + "D0Ev")));
            memory.write<uint32_t>(vt + 16,
                                loader.trapForSymbol("__ZNSt3__16locale5facet16__on_zero_sharedEv"));
            for (size_t i = 0; i < f.virtuals.size(); ++i)
                memory.write<uint32_t>(vt + 20 + 4 * static_cast<uint32_t>(i),
                                    loader.trapForSymbol(own(std::string("__ZNK") + f.cls + f.virtuals[i])));
            out[std::string("__ZTV") + f.ti_name] = vt;
            if (const uint32_t obj = heap_.alloc(f.size)) {
                memset(memory.host(obj), 0, f.size);
                memory.write<uint32_t>(obj, vt + 8);
                memory.write<uint32_t>(obj + 4, 0x40000000u);
                out[f.key] = obj;
            }
            // The id: a once_flag and the index, eight bytes, filled in by
            // locale::id::__get the first time one is asked for.
            if (const uint32_t cell = heap_.alloc(8)) {
                memset(memory.host(cell), 0, 8);
                out[f.id] = cell;
            }
        }
        // numpunct<char>'s own members: '.' at +8, ',' at +9, and an empty
        // grouping string at +12 -- the offsets the class reads them at.
        if (const uint32_t np = out["ios32 std::__1::numpunct<char>"]) {
            memory.write<uint8_t>(np + 8, '.');
            memory.write<uint8_t>(np + 9, ',');
        }
        // __codecvt_utf8<wchar_t>'s type_info, which a guest's codecvt_utf8
        // names as its base; its members are answered by name.
        out["__ZTINSt3__114__codecvt_utf8IwEE"] = typeInfo("NSt3__114__codecvt_utf8IwEE");
        // And __codecvt_utf8_utf16<char16_t>'s, which wstring_convert's
        // codecvt_utf8_utf16 names the same way, for a guest's from_bytes.
        out["__ZTINSt3__120__codecvt_utf8_utf16IDsEE"] =
            typeInfo("NSt3__120__codecvt_utf8_utf16IDsEE");
    }
    // The three error categories libc++ hands out by reference, each one
    // word -- the vptr -- over error_category's seven slots: the two
    // destructors, name, default_error_condition, the two equivalents, and
    // message. The base's own three are answered by name for a guest's
    // category as well, which inherits them.
    {
        const uint32_t ti_cat = typeInfo("NSt3__114error_categoryE");
        out["__ZTINSt3__114error_categoryE"] = ti_cat;
        struct Cat { const char* key; const char* cls; bool own_condition; };
        static const Cat kCats[] = {
            {"ios32 std::__1::generic_category", "St3__124__generic_error_category", false},
            {"ios32 std::__1::system_category", "St3__123__system_error_category", true},
            {"ios32 std::__1::future_category", "St3__123__future_error_category", false},
        };
        std::deque<std::string> names;
        auto own = [&](const std::string& s) {
            names.push_back(s);
            return names.back().c_str();
        };
        for (const Cat& c : kCats) {
            const std::string cls = c.cls;
            const uint32_t vt = table({
                0, static_cast<int32_t>(ti_cat),
                own("__ZN" + cls + "D1Ev"), own("__ZN" + cls + "D0Ev"),
                own("__ZNK" + cls + "4nameEv"),
                c.own_condition ? own("__ZNK" + cls + "23default_error_conditionEi")
                                : "__ZNKSt3__114error_category23default_error_conditionEi",
                "__ZNKSt3__114error_category10equivalentEiRKNS_15error_conditionE",
                "__ZNKSt3__114error_category10equivalentERKNS_10error_codeEi",
                own("__ZNK" + cls + "7messageEi"),
            });
            if (const uint32_t obj = vt ? heap_.alloc(4) : 0) {
                memory.write<uint32_t>(obj, vt + 8);
                out[c.key] = obj;
            }
        }
    }
    // __assoc_sub_state, the shared state of a promise<void> and its future:
    // a __shared_count -- vptr and owners -- and then the stored exception, a
    // mutex at +12, a condition variable at +56 and the state bits at +84,
    // 88 bytes in all, which is what clang lays it out as over the SDK's
    // <future>. Its table is __shared_count's three slots and __execute.
    {
        const uint32_t ti_count = typeInfo("NSt3__114__shared_countE");
        const uint32_t ti_assoc = typeInfo("NSt3__117__assoc_sub_stateE");
        out["__ZTINSt3__114__shared_countE"] = ti_count;
        out["__ZTINSt3__117__assoc_sub_stateE"] = ti_assoc;
        out["__ZTVNSt3__117__assoc_sub_stateE"] = table({
            0, static_cast<int32_t>(ti_assoc),
            "__ZNSt3__117__assoc_sub_stateD1Ev", "__ZNSt3__117__assoc_sub_stateD0Ev",
            "__ZNSt3__117__assoc_sub_state16__on_zero_sharedEv",
            "__ZNSt3__117__assoc_sub_state9__executeEv",
        });
        // The two control-block bases an inlined __shared_ptr_emplace stores
        // while it is being built: their pure virtuals are __cxa_pure_virtual,
        // as the compiler writes them, and __get_deleter sits before the weak
        // hook -- see the release shims in LibcBridge::call.
        out["__ZTVNSt3__114__shared_countE"] = table({
            0, static_cast<int32_t>(ti_count),
            "__ZNSt3__114__shared_countD1Ev", "__ZNSt3__114__shared_countD0Ev",
            "___cxa_pure_virtual",
        });
        out["__ZTVNSt3__119__shared_weak_countE"] = table({
            0, static_cast<int32_t>(ti_cxx_weak_count),
            "__ZNSt3__119__shared_weak_countD1Ev", "__ZNSt3__119__shared_weak_countD0Ev",
            "___cxa_pure_virtual",
            "__ZNKSt3__119__shared_weak_count13__get_deleterERKSt9type_info",
            "___cxa_pure_virtual",
        });
    }

    auto built = out.find(sym);
    return built == out.end() ? 0 : built->second;
}
