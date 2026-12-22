// Part of core/src/bridge/libc_bridge.mm: libstdc++'s basic_string as the guest lays it out, the armv7 jmp_buf, and the constants of the exception tables.
// ---- libstdc++'s std::basic_string, at either width
//
// One pointer to the characters, with a twelve-byte header in front of them:
// length, capacity, refcount -- counts of characters, not bytes. A refcount
// of zero is one owner and below zero is libstdc++'s leaked mark, which means
// the same; above zero the representation is shared and a change makes the
// string a copy of its own. See case 169's sread and swrite, which this is
// for any width.
template <class T>
class GuestCowString {
public:
    GuestCowString(GuestMemory& memory, GuestHeap& heap) : memory_(memory), heap_(heap) {}
    using Text = std::basic_string<T>;
    T at(uint32_t from, uint32_t i) const { return memory_.read<T>(from + i * sizeof(T)); }
    uint32_t data(uint32_t self) const { return self ? memory_.read<uint32_t>(self) : 0; }
    uint32_t rep(uint32_t self) const {
        const uint32_t d = data(self);
        return d >= 12 && memory_.regionEnd(d - 12) >= d ? d - 12 : 0;
    }
    uint32_t size(uint32_t self) const {
        const uint32_t r = rep(self);
        return r ? memory_.read<uint32_t>(r) : 0;
    }
    Text read(uint32_t from, uint32_t n) const {
        Text s;
        if (n && memory_.regionEnd(from) < from + static_cast<uint64_t>(n) * sizeof(T)) return s;
        s.reserve(n);
        for (uint32_t i = 0; i < n; ++i) s.push_back(at(from, i));
        return s;
    }
    Text readTerminated(uint32_t from) const {
        Text s;
        while (from && s.size() < (1u << 22)) {
            const uint32_t here = from + static_cast<uint32_t>(s.size()) * sizeof(T);
            if (memory_.regionEnd(here) < here + sizeof(T)) break;
            const T c = memory_.read<T>(here);
            if (!c) break;
            s.push_back(c);
        }
        return s;
    }
    Text whole(uint32_t self) const {
        const uint32_t r = rep(self);
        return r ? read(r + 12, memory_.read<uint32_t>(r)) : Text();
    }
    // A representation of its own with room for `cap`, refcount zero.
    uint32_t create(uint32_t len, uint32_t cap) {
        const uint32_t r = heap_.alloc(12 + (cap + 1) * sizeof(T));
        if (!r) return 0;
        memory_.write<uint32_t>(r, len);
        memory_.write<uint32_t>(r + 4, cap);
        memory_.write<uint32_t>(r + 8, 0);
        memory_.write<T>(r + 12 + len * sizeof(T), 0);
        return r;
    }
    bool write(uint32_t self, const Text& text) {
        const uint32_t len = static_cast<uint32_t>(text.size());
        const uint32_t d = data(self), r = rep(self);
        uint32_t cap = r ? memory_.read<uint32_t>(r + 4) : 0;
        const int32_t refs = r ? static_cast<int32_t>(memory_.read<uint32_t>(r + 8)) : 1;
        if (memory_.regionEnd(d) < static_cast<uint64_t>(d) + (cap + 1ull) * sizeof(T)) cap = 0;
        if (r && refs <= 0 && len <= cap) {
            memory_.write<uint32_t>(r, len);
            for (uint32_t i = 0; i < len; ++i) memory_.write<T>(d + i * sizeof(T), text[i]);
            memory_.write<T>(d + len * sizeof(T), 0);
            return true;
        }
        uint32_t want = len;
        if (want > cap && want < 2 * cap) want = 2 * cap;
        const uint32_t grown = create(len, want);
        if (!grown) return false;
        for (uint32_t i = 0; i < len; ++i) memory_.write<T>(grown + 12 + i * sizeof(T), text[i]);
        if (r) {
            if (refs > 0) memory_.write<uint32_t>(r + 8, static_cast<uint32_t>(refs - 1));
            else heap_.free(r);
        }
        memory_.write<uint32_t>(self, grown + 12);
        return true;
    }
    // One more character where write() would have put it in place: a
    // representation of the string's own with room left. False, with nothing
    // touched, for any other -- shared, full, or the empty one -- which is
    // write()'s to copy. A string filled a character at a time after a
    // reserve() is a call here for each, and reading the whole of it out and
    // writing it back for each made the filling quadratic.
    bool pushBack(uint32_t self, T c) {
        const uint32_t d = data(self), r = rep(self);
        if (!r) return false;
        const uint32_t len = memory_.read<uint32_t>(r), cap = memory_.read<uint32_t>(r + 4);
        if (static_cast<int32_t>(memory_.read<uint32_t>(r + 8)) > 0 || len >= cap) return false;
        if (memory_.regionEnd(d) < static_cast<uint64_t>(d) + (cap + 1ull) * sizeof(T)) return false;
        memory_.write<T>(d + len * sizeof(T), c);
        memory_.write<T>(d + (len + 1) * sizeof(T), 0);
        memory_.write<uint32_t>(r, len + 1);
        return true;
    }
    // A raw object becomes the given text in a representation of its own.
    bool construct(uint32_t self, const Text& text) {
        const uint32_t r = create(static_cast<uint32_t>(text.size()), static_cast<uint32_t>(text.size()));
        if (!r) return false;
        for (size_t i = 0; i < text.size(); ++i)
            memory_.write<T>(r + 12 + static_cast<uint32_t>(i) * sizeof(T), text[i]);
        memory_.write<uint32_t>(self, r + 12);
        return true;
    }

private:
    GuestMemory& memory_;
    GuestHeap& heap_;
};

// The methods of libstdc++'s string at either width that case 169 does not
// spell out. `method` is the mangled name after the class, with the
// character's letter written as '%', the class's own reference ("Ss", or
// "S2_" for the wide one) as '$', and the allocator's ("SaIcE", "S1_") as
// '@'. False, with `err` empty, for a method this does not know.
template <class T>
bool libstdcxxStringMethod(const std::string& method, bool konst, Args& a, CpuState& cpu,
                           GuestMemory& memory, GuestHeap& heap, std::string* err) {
    GuestCowString<T> S(memory, heap);
    using Text = typename GuestCowString<T>::Text;
    const bool wide = sizeof(T) == 4;
    auto is = [&](const char* pattern, bool k = false) {
        if (k != konst) return false;
        std::string want;
        for (const char* p = pattern; *p; ++p) {
            if (*p == '%') want += wide ? "w" : "c";
            else if (*p == '$') want += wide ? "S2_" : "Ss";
            else if (*p == '@') want += wide ? "S1_" : "SaIcE";
            else want += *p;
        }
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
        return S.write(self, s) ? out(self) : fail("out of guest heap growing a std::string");
    };
    auto tail = [](const std::string& m, const char* t) {
        const size_t n = strlen(t);
        return m.size() >= n && m.compare(m.size() - n, n, t) == 0;
    };
    const bool counted = tail(method, wide ? "PKwm" : "PKcm");

    if (is("6appendEm%")) {
        const uint32_t self = a.next(), n = a.next();
        Text s = S.whole(self);
        s.append(n, static_cast<T>(a.next()));
        return stored(self, s);
    }
    if (is("6appendEPK%") || is("6appendEPK%m")) {
        const uint32_t self = a.next(), from = a.next();
        Text s = S.whole(self);
        s += counted ? S.read(from, a.next()) : S.readTerminated(from);
        return stored(self, s);
    }
    if (is("6appendERK$") || is("6appendERK$mm")) {
        const uint32_t self = a.next(), other = a.next();
        const Text o = S.whole(other);
        Text s = S.whole(self);
        if (tail(method, "mm")) {
            const uint32_t pos = a.next(), n = a.next();
            if (pos > o.size()) return fail("std::basic_string::append past the end");
            s += o.substr(pos, posIn(n));
        } else {
            s += o;
        }
        return stored(self, s);
    }
    if (is("9push_backE%")) {
        const uint32_t self = a.next();
        const T c = static_cast<T>(a.next());
        if (S.pushBack(self, c)) return true;
        Text s = S.whole(self);
        s.push_back(c);
        return S.write(self, s) || fail("out of guest heap growing a std::string");
    }
    if (is("6resizeEm%")) {
        const uint32_t self = a.next(), n = a.next();
        Text s = S.whole(self);
        s.resize(n, static_cast<T>(a.next()));
        return S.write(self, s) || fail("out of guest heap growing a std::string");
    }
    // reserve(n): a representation of its own with at least that room, the
    // characters kept.
    if (is("7reserveEm")) {
        const uint32_t self = a.next(), n = a.next();
        const Text s = S.whole(self);
        const uint32_t r = S.rep(self);
        const uint32_t cap = r ? memory.read<uint32_t>(r + 4) : 0;
        const int32_t refs = r ? static_cast<int32_t>(memory.read<uint32_t>(r + 8)) : 1;
        if (r && refs <= 0 && n <= cap) return true;
        const uint32_t grown = S.create(static_cast<uint32_t>(s.size()),
                                        std::max<uint32_t>(n, static_cast<uint32_t>(s.size())));
        if (!grown) return fail("out of guest heap growing a std::string");
        for (size_t i = 0; i < s.size(); ++i)
            memory.write<T>(grown + 12 + static_cast<uint32_t>(i) * sizeof(T), s[i]);
        if (r) {
            if (refs > 0) memory.write<uint32_t>(r + 8, static_cast<uint32_t>(refs - 1));
            else heap.free(r);
        }
        memory.write<uint32_t>(self, grown + 12);
        return true;
    }
    if (is("6assignEPK%") || is("6assignEPK%m")) {
        const uint32_t self = a.next(), from = a.next();
        return stored(self, counted ? S.read(from, a.next()) : S.readTerminated(from));
    }
    if (is("6assignERK$mm")) {
        const uint32_t self = a.next(), other = a.next(), pos = a.next(), n = a.next();
        const Text o = S.whole(other);
        if (pos > o.size()) return fail("std::basic_string::assign past the end");
        return stored(self, o.substr(pos, posIn(n)));
    }
    if (is("6assignEm%")) {
        const uint32_t self = a.next(), n = a.next();
        return stored(self, Text(n, static_cast<T>(a.next())));
    }
    if (is("5eraseEmm")) {
        const uint32_t self = a.next(), pos = a.next(), n = a.next();
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::erase past the end");
        s.erase(pos, posIn(n));
        return stored(self, s);
    }
    if (is("6insertEmm%")) {
        const uint32_t self = a.next(), pos = a.next(), n = a.next();
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::insert past the end");
        s.insert(pos, n, static_cast<T>(a.next()));
        return stored(self, s);
    }
    if (is("6insertEmPK%") || is("6insertEmPK%m")) {
        const uint32_t self = a.next(), pos = a.next(), from = a.next();
        const Text add = counted ? S.read(from, a.next()) : S.readTerminated(from);
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::insert past the end");
        s.insert(pos, add);
        return stored(self, s);
    }
    if (is("6insertEmRK$")) {
        const uint32_t self = a.next(), pos = a.next(), other = a.next();
        const Text add = S.whole(other);
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::insert past the end");
        s.insert(pos, add);
        return stored(self, s);
    }
    if (is("7replaceEmmPK%m") || is("15_M_replace_safeEmmPK%m")) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), from = a.next();
        const Text with = S.read(from, a.next());
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::replace past the end");
        s.replace(pos, posIn(n1), with);
        return stored(self, s);
    }
    if (is("7replaceEmmm%") || is("14_M_replace_auxEmmm%")) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), n2 = a.next();
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::replace past the end");
        s.replace(pos, posIn(n1), n2, static_cast<T>(a.next()));
        return stored(self, s);
    }
    if (is("7replaceEmmRK$mm") || is("7replaceEmmRK$")) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), other = a.next();
        const Text o = S.whole(other);
        Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::replace past the end");
        if (tail(method, "mm")) {
            const uint32_t pos2 = a.next(), n2 = a.next();
            if (pos2 > o.size()) return fail("std::basic_string::replace past the end");
            s.replace(pos, posIn(n1), o.substr(pos2, posIn(n2)));
        } else {
            s.replace(pos, posIn(n1), o);
        }
        return stored(self, s);
    }
    // replace(i1, i2, k1, k2): two iterators into the string, which are
    // addresses in its own buffer, and a range of characters to put there.
    if (!wide && method == "7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_PKcS4_") {
        const uint32_t self = a.next(), i1 = a.next(), i2 = a.next(), k1 = a.next(), k2 = a.next();
        const uint32_t base = S.data(self);
        Text s = S.whole(self);
        if (i1 < base || i2 < i1 || i2 - base > s.size() || k2 < k1)
            return fail("std::string::replace with iterators that are not its own");
        s.replace(i1 - base, i2 - i1, S.read(k1, k2 - k1));
        return stored(self, s);
    }
    // rbegin() and rend(): a reverse_iterator, which is one pointer but comes
    // back in memory -- the caller's buffer in r0, the string in r1. It
    // derives from the empty std::iterator, and an aggregate with a base and a
    // field is not "integer-like" to APCS, so gcc 4.2 and clang both pass the
    // buffer: a guest built by each was seen reading the iterator back out of
    // the stack slot it passed. Answered in r0 with r0 taken for the string,
    // the iterator never reaches the slot and the guest reads the character
    // before address zero. begin() and end() are __normal_iterator, which has
    // no base and does come back in r0. rbegin is the end and rend the start;
    // the non-const forms leak the representation first, as every non-const
    // accessor does.
    const bool rbegin = is("6rbeginEv") || is("6rbeginEv", true);
    if (rbegin || is("4rendEv") || is("4rendEv", true)) {
        const uint32_t buf = a.next(), self = a.next();
        if (memory.regionEnd(buf) < static_cast<uint64_t>(buf) + 4)
            return fail("std::basic_string reverse iterator with nowhere to put it");
        if (!konst) {
            if (!S.write(self, S.whole(self))) return fail("out of guest heap growing a std::string");
            if (const uint32_t r = S.rep(self)) memory.write<uint32_t>(r + 8, 0xFFFFFFFFu);
        }
        memory.write<uint32_t>(buf, S.data(self) + (rbegin ? S.size(self) * sizeof(T) : 0));
        return out(buf);
    }
    // ---- construction, and the static helpers the inlined half calls
    if (is("C1EPK%mRK@") || is("C2EPK%mRK@") || is("C1EPK%RK@") || is("C2EPK%RK@")) {
        const uint32_t self = a.next(), from = a.next();
        const Text s = tail(method, wide ? "PKwmRKS1_" : "PKcmRKSaIcE") ? S.read(from, a.next())
                                                                      : S.readTerminated(from);
        return S.construct(self, s) ? out(self) : fail("out of guest heap building a std::string");
    }
    if (is("C1Em%RK@") || is("C2Em%RK@")) {
        const uint32_t self = a.next(), n = a.next();
        const T c = static_cast<T>(a.next());
        return S.construct(self, Text(n, c)) ? out(self) : fail("out of guest heap building a std::string");
    }
    if (is("C1ERK$mm") || is("C2ERK$mm")) {
        const uint32_t self = a.next(), other = a.next(), pos = a.next(), n = a.next();
        const Text o = S.whole(other);
        if (pos > o.size()) return fail("std::basic_string substring starts past the end");
        return S.construct(self, o.substr(pos, posIn(n))) ? out(self)
                                                           : fail("out of guest heap building a std::string");
    }
    // _S_construct(n, c, alloc): the characters of a new representation.
    if (is("12_S_constructEm%RK@")) {
        const uint32_t n = a.next();
        const T c = static_cast<T>(a.next());
        const uint32_t r = S.create(n, n);
        if (!r) return fail("out of guest heap building a std::string");
        for (uint32_t i = 0; i < n; ++i) memory.write<T>(r + 12 + i * sizeof(T), c);
        return out(r + 12);
    }
    if (is("13_S_copy_charsEP%S_S_") || is("13_S_copy_charsEP%S0_S0_")) {
        const uint32_t p = a.next(), k1 = a.next(), k2 = a.next();
        if (k2 < k1) return true;
        const Text s = S.read(k1, (k2 - k1) / sizeof(T));
        for (size_t i = 0; i < s.size(); ++i) memory.write<T>(p + static_cast<uint32_t>(i) * sizeof(T), s[i]);
        return true;
    }
    // _M_copy(d, s, n), _M_move(d, s, n) and _M_assign(d, n, c): the three
    // statics <basic_string.h> of gcc 4.2 does its character work through,
    // each one assignment when n is 1 and traits' copy, move or assign
    // otherwise. A guest that did not inline them calls one for every string
    // it builds. The run is read whole before it is written, so a move over
    // itself is a move; a count of nothing touches neither address.
    if (is("7_M_copyEP%PK%m") || is("7_M_moveEP%PK%m")) {
        const uint32_t d = a.next(), s = a.next(), n = a.next();
        if (!n) return true;
        const uint64_t bytes = static_cast<uint64_t>(n) * sizeof(T);
        if (memory.regionEnd(s) < s + bytes || memory.regionEnd(d) < d + bytes)
            return fail("std::basic_string::_M_copy between memory that is not there");
        const Text run = S.read(s, n);
        for (uint32_t i = 0; i < n; ++i) memory.write<T>(d + i * sizeof(T), run[i]);
        return true;
    }
    if (is("9_M_assignEP%m%")) {
        const uint32_t d = a.next(), n = a.next();
        const T c = static_cast<T>(a.next());
        if (!n) return true;
        if (memory.regionEnd(d) < d + static_cast<uint64_t>(n) * sizeof(T))
            return fail("std::basic_string::_M_assign into memory that is not there");
        for (uint32_t i = 0; i < n; ++i) memory.write<T>(d + i * sizeof(T), c);
        return true;
    }
    // _Rep::_S_create(capacity, old_capacity, alloc): a header with room, its
    // length left for the caller. libstdc++ doubles a growth that is less than
    // twice what was there.
    if (is("4_Rep9_S_createEmmRK@")) {
        uint32_t cap = a.next();
        const uint32_t old = a.next();
        if (cap > old && cap < 2 * old) cap = 2 * old;
        const uint32_t r = S.create(0, cap);
        return r ? out(r) : fail("out of guest heap building a std::string");
    }
    // ---- the ones that only look
    auto findish = [&](const char* name, auto op) -> int {
        const std::string n(name);
        if (is((n + "EPK%mm").c_str(), true) || is((n + "EPK%m").c_str(), true)) {
            const uint32_t self = a.next(), from = a.next(), pos = a.next();
            const Text t = tail(method, wide ? "PKwmm" : "PKcmm") ? S.read(from, a.next())
                                                                  : S.readTerminated(from);
            return out(pos32(op(S.whole(self), t, posIn(pos)))) ? 1 : 0;
        }
        if (is((n + "E%m").c_str(), true)) {
            const uint32_t self = a.next();
            const T c = static_cast<T>(a.next());
            const uint32_t pos = a.next();
            return out(pos32(op(S.whole(self), Text(1, c), posIn(pos)))) ? 1 : 0;
        }
        if (is((n + "ERK$m").c_str(), true)) {
            const uint32_t self = a.next(), other = a.next(), pos = a.next();
            return out(pos32(op(S.whole(self), S.whole(other), posIn(pos)))) ? 1 : 0;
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
    // compare answers the difference libstdc++'s own does: of the first
    // characters that differ, or else of the lengths.
    auto sign = [](int c) { return static_cast<uint32_t>(c < 0 ? -1 : c > 0 ? 1 : 0); };
    if (is("7compareERK$", true)) {
        const uint32_t self = a.next(), other = a.next();
        return out(sign(S.whole(self).compare(S.whole(other))));
    }
    if (is("7compareEPK%", true)) {
        const uint32_t self = a.next(), from = a.next();
        return out(sign(S.whole(self).compare(S.readTerminated(from))));
    }
    if (is("7compareEmmRK$", true) || is("7compareEmmRK$mm", true)) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), other = a.next();
        const Text s = S.whole(self), o = S.whole(other);
        if (pos > s.size()) return fail("std::basic_string::compare past the end");
        if (!tail(method, "mm")) return out(sign(s.compare(pos, posIn(n1), o)));
        const uint32_t pos2 = a.next(), n2 = a.next();
        if (pos2 > o.size()) return fail("std::basic_string::compare past the end");
        return out(sign(s.compare(pos, posIn(n1), o, pos2, posIn(n2))));
    }
    if (is("7compareEmmPK%", true) || is("7compareEmmPK%m", true)) {
        const uint32_t self = a.next(), pos = a.next(), n1 = a.next(), from = a.next();
        const Text t = counted ? S.read(from, a.next()) : S.readTerminated(from);
        const Text s = S.whole(self);
        if (pos > s.size()) return fail("std::basic_string::compare past the end");
        return out(sign(s.compare(pos, posIn(n1), t)));
    }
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
    if (is("8capacityEv", true)) {
        const uint32_t r = S.rep(a.next());
        return out(r ? memory.read<uint32_t>(r + 4) : 0);
    }
    return false;
}



// Where setjmp leaves the guest's own state, inside the buffer the guest
// allocated: armv7's own _setjmp layout, word for word, because guests read
// and write it. r4-r8, r10 and r11 in a run from the start -- r9 is a scratch
// register on iOS and the real one leaves it out -- then sp and lr, then the
// callee-saved half of the VFP file. 100 bytes of _JBLEN's 112.
//
// It was a layout of this side's own, a magic word first and the run one word
// in, on the grounds that a jmp_buf is opaque. It is not, to a coroutine
// library: an engine shared by several games makes a context by calling setjmp
// and then writing a stack into word 7 and an entry point into word 8, and its
// first longjmp is how the coroutine starts. Here those words were r10 and r11,
// the longjmp went back to where setjmp had been called, and UIApplicationMain
// -- the coroutine -- never ran.
constexpr uint32_t kJmpBufR10 = 20;
constexpr uint32_t kJmpBufSp = 28;
constexpr uint32_t kJmpBufLr = 32;
constexpr uint32_t kJmpBufVfp = 36;
constexpr uint32_t kJmpBufSize = kJmpBufVfp + 8 * 8;

// The unwinder's frame, which is a different thing from the jmp_buf above and
// unlike it is not a layout this side may choose: the guest's own compiled
// code fills these fields in, and the guest's own personality routine is
// handed a pointer to the whole struct. Read back off two apps built by two
// compilers rather than copied out of a header -- a function in ARM in one and
// a function in Thumb in the other both store the personality routine at +24,
// the language-specific data at +28 and the three words of __builtin_setjmp's
// buffer at +32.
//
// r7 is the frame pointer in both instruction sets on this platform, which is
// why one set of offsets serves the ARM app and the Thumb one alike.
// DWARF's variable-length integers, which is what an exception table is made
// of. Bounded by the section the table lives in: a truncated table is the
// guest's to be wrong about, and reading past it is this side's fault.
struct LebReader {
    const GuestMemory* memory;
    uint32_t at = 0, end = 0;
    bool bad = false;
    uint8_t byte() {
        if (at >= end) { bad = true; return 0; }
        return memory->read<uint8_t>(at++);
    }
    uint32_t uleb() {
        uint32_t r = 0, shift = 0;
        for (;;) {
            uint8_t c = byte();
            if (bad) return 0;
            if (shift < 32) r |= static_cast<uint32_t>(c & 0x7f) << shift;
            shift += 7;
            if (!(c & 0x80)) return r;
        }
    }
    int32_t sleb() {
        int32_t r = 0;
        uint32_t shift = 0;
        for (;;) {
            uint8_t c = byte();
            if (bad) return 0;
            if (shift < 32) r |= static_cast<int32_t>(c & 0x7f) << shift;
            shift += 7;
            if (!(c & 0x80)) {
                if (shift < 32 && (c & 0x40)) r |= -(1 << shift);
                return r;
            }
        }
    }
};

// The pointer encodings an exception table uses, of which these tables use
// four: omitted, a plain uleb128 for the call sites, and for the type entries
// indirect|pcrel|sdata4 or an absolute word (see below). A zero *stored* value is a null
// pointer and not an address relative to anything -- which is how a
// `@catch (...)` is written, and a guest may have no other kind of catch.
constexpr uint8_t kDwEhPeOmit = 0xff;
constexpr uint8_t kDwEhPeIndirect = 0x80;
// What a stored value is relative to, and how wide it is. A type entry is
// either absolute -- what gcc 4.0/4.2 writes for a program built
// -mdynamic-no-pic, where the slot is a plain word the loader binds through a
// relocation to the type_info itself -- or relative to the slot it is stored
// in, which is what position-independent code gets and usually with the
// indirect bit as well. Both are four bytes on this guest.
constexpr uint8_t kDwEhPeFormatMask = 0x0f;
constexpr uint8_t kDwEhPeAbsptr = 0x00;
constexpr uint8_t kDwEhPeUdata4 = 0x03;
constexpr uint8_t kDwEhPeSdata4 = 0x0b;
constexpr uint8_t kDwEhPeApplMask = 0x70;
constexpr uint8_t kDwEhPePcrel = 0x10;

constexpr uint32_t kSjLjPrev = 0;
constexpr uint32_t kSjLjCallSite = 4;
constexpr uint32_t kSjLjData = 8;  // the four words _Unwind_GetGR indexes
constexpr uint32_t kSjLjDataSlots = 4;
constexpr uint32_t kSjLjPersonality = 24;
constexpr uint32_t kSjLjLsda = 28;
constexpr uint32_t kSjLjJbufFp = 32;
constexpr uint32_t kSjLjJbufPc = 36;
constexpr uint32_t kSjLjJbufSp = 40;
constexpr uint32_t kSjLjFrameSize = 44;
// A chain longer than this is a chain that loops back on itself. Generous,
// because a real C++ stack is thousands of frames deep and stopping a legal
// unwind would be worse than the hang this is here to prevent.
constexpr uint32_t kSjLjMaxFrames = 1u << 16;

// _Unwind_Exception: what a raise is given, and the only pointer the C++ ABI
// passes about. A guest's own __cxa_throw writes the class at obj-0x14 and the
// cleanup routine at obj-0xc, then raises with obj-0x14 -- so the header
// libstdc++ keeps in front of it is 44 bytes and the object itself begins 20
// bytes after this struct starts.
constexpr uint32_t kUnwindExcClass = 0;  // eight bytes
constexpr uint32_t kUnwindExcCleanup = 8;
constexpr uint32_t kUnwindExcPrivate1 = 12;
constexpr uint32_t kUnwindExcPrivate2 = 16;
constexpr uint32_t kUnwindExcSize = 20;
// That header, addressed backwards from the _Unwind_Exception the way every
// caller of it has to. A guest's own __cxa_rethrow reads the handler count at
// header+20 and rejoins the exception at header+44, which is what fixes both
// of these.
constexpr uint32_t kCxaHeaderSize = 44;
constexpr uint32_t kCxaHandlerCount = 20;
constexpr uint32_t kCxaAdjustedPtr = 40;
// The rest of that header, which __cxa_throw below has to fill in and so has
// to name. These are not measured from an app the way the two above are;
// nothing in the census defines __cxa_throw *and* imports the pieces, so there
// is no guest copy left to read them off. They are the only arrangement the
// two measured offsets allow: __cxa_exception opens with five pointers and
// then the handler count, and the count is at 20.
//
// The five words between the count and the adjusted pointer at 40 are the
// personality routine's own scratch on a real runtime -- the switch value it
// chose, the action record it stopped at, the language-specific data. They
// stay zero here and are not named, because this side's personality keeps that
// in the unwind frame instead; see sjljPersonality, which writes the call site
// and the filter into the frame and nothing at all into the exception.
constexpr uint32_t kCxaExceptionType = 0;
constexpr uint32_t kCxaDestructor = 4;
constexpr uint32_t kCxaUnexpectedHandler = 8;
constexpr uint32_t kCxaTerminateHandler = 12;
constexpr uint32_t kCxaNextException = 16;
// The whole prefix an allocation carries: the bookkeeping and then the
// _Unwind_Exception, with the thrown object after both.
constexpr uint32_t kCxaPrefixSize = kCxaHeaderSize + kUnwindExcSize;
// The C++ runtime's throw and failed-cast entry points, by name, for the
// shims that raise from inside the chain. Named out here rather than spelled
// at the call: an entry name the chain spells is one kLibcEntry must let in no
// later than that case, and these two are answered much further down.
constexpr const char kCxaThrowName[] = "___cxa_throw";
constexpr const char kCxaBadCastName[] = "___cxa_bad_cast";
// "GNUCC++\0", the exception class every GNU-ABI C++ runtime raises with, as
// the two 32-bit words a little-endian guest sees. It is what tells a
// personality routine that the exception in front of it has a __cxa_exception
// behind it -- which for the routine below is the difference between reading a
// std::type_info at exc-44 and reading an Objective-C object at exc+20. Both
// are this side's own allocations, so the only requirement is that the two are
// told apart; using the class the real runtime uses costs nothing and means a
// guest that carries its own unwinder would agree.
constexpr uint32_t kCxxExcClassLo = 0x432B2B00;  // 'C','+','+','\0'
constexpr uint32_t kCxxExcClassHi = 0x474E5543;  // 'G','N','U','C'

// _Unwind_Reason_Code and _Unwind_Action. Taken from the guest rather than
// assumed: a guest's own __gxx_personality_sj0 answers 3 for a version it does
// not know, 6 when it has found a handler, 7 to have one installed and 8 to
// carry on, and tests its action argument against 6 for the pair that means
// "the handler frame, cleaning up".
enum : uint32_t {
    kUrcNoReason = 0,
    kUrcForeignExceptionCaught = 1,
    kUrcFatalPhase2Error = 2,
    kUrcFatalPhase1Error = 3,
    kUrcNormalStop = 4,
    kUrcEndOfStack = 5,
    kUrcHandlerFound = 6,
    kUrcInstallContext = 7,
    kUrcContinueUnwind = 8,
};
enum : uint32_t {
    kUaSearchPhase = 1,
    kUaCleanupPhase = 2,
    kUaHandlerFrame = 4,
    kUaForceUnwind = 8,
};

// An Objective-C exception in flight. The first twenty bytes are the
// _Unwind_Exception every unwinder passes about; the object goes after it,
// which is where libobjc keeps it too. Both ends of this are on this side --
// the raise below writes it and objc_begin_catch reads it -- so the only
// requirement is that the header is the shape the driver already checks.
constexpr uint32_t kObjcExcObject = 20;
constexpr uint32_t kObjcExcSize = 24;
// "OBJC" and a nul, in the two words the class occupies. Nothing the guest
// runs looks at it -- its personality routine is this one -- but an unwinder
// that meets a foreign exception is supposed to be able to tell, and writing
// something meaningful costs nothing.
constexpr uint32_t kObjcExcClassLo = 0x434a424f;  // 'OBJC'
constexpr uint32_t kObjcExcClassHi = 0;

// Whether the _Unwind_Exception at `exc` is one of those: an exception the
// C++ runtime did not make and has no header in front of. The C++ ABI calls
// it foreign, and each of its entry points asks before it reads a header.
inline bool foreignException(GuestMemory& memory, uint32_t exc) {
    return exc && memory.regionEnd(exc) >= static_cast<uint64_t>(exc) + kObjcExcSize &&
           memory.read<uint32_t>(exc + kUnwindExcClass) == kObjcExcClassLo &&
           memory.read<uint32_t>(exc + kUnwindExcClass + 4) == kObjcExcClassHi;
}
