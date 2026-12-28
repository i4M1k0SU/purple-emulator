// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libstdc++'s std::string.
    // The one accessor that is a call rather than an inline: at() is the
    // checked subscript, so it exists out of line to have somewhere to throw
    // from. What it answers is a reference -- the address of the character --
    // which on this side is the guest address of the byte inside the string's
    // own representation.
    //
    // Out of range is the guest's error and the library's answer is an
    // exception this has nowhere to throw; clamping is what the rest of this
    // file does with the same problem, and it at least leaves the guest a
    // character it owns rather than an address it does not.
    if (sym == "__ZNSs2atEm" || sym == "__ZNKSs2atEm") {
        uint32_t self = a.next();
        uint32_t pos = a.next();
        // The characters have to be this string's own before their address is
        // handed out: another string sharing the representation would see the
        // guest's write through the reference.
        std::string text = stext(self);
        if (sym == "__ZNSs2atEm" && !swrite(self, text)) return false;
        uint32_t data = memory.read<uint32_t>(self);
        if (!data) { ret32(cpu, 0); return true; }
        if (pos > text.size()) pos = static_cast<uint32_t>(text.size());
        ret32(cpu, data + pos);
        return true;
    }
    // _S_copy_chars(p, k1, k2) over const iterators, and max_size():
    // ((npos - sizeof(_Rep_base)) / sizeof(char) - 1) / 4, libstdc++'s own
    // arithmetic for the largest string it will make.
    if (sym == "__ZNSs13_S_copy_charsEPcN9__gnu_cxx17__normal_iteratorIPKcSsEES4_") {
        const uint32_t dst = a.next(), k1 = a.next(), k2 = a.next();
        if (k2 > k1 && range(k1, k2 - k1) && range(dst, k2 - k1))
            memmove(memory.host(dst), memory.host(k1), k2 - k1);
        return true;
    }
    if (sym == "__ZNKSs8max_sizeEv") {
        ret32(cpu, ((0xFFFFFFFFu - 12u) - 1u) / 4u);
        return true;
    }
    // The rest of what a std::string cannot inline. Each one is its own
    // signature and they all end the same way, so the shape is: take the
    // characters, do to them what the name says, put them back.
    //
    // A position past the end is the guest's error rather than ours -- the
    // library throws out_of_range and this has nowhere to throw to -- so it is
    // clamped, which at least leaves a string the guest can go on using.
    {
        const bool s_append_cn = sym == "__ZNSs6appendEPKcm";
        const bool s_append_s = sym == "__ZNSs6appendERKSs" || sym == "__ZNSspLERKSs";
        const bool s_append_nc = sym == "__ZNSs6appendEmc";
        const bool s_assign_cn = sym == "__ZNSs6assignEPKcm";
        // operator=(const basic_string&) is assign(const basic_string&), and
        // assign takes a representation of its own rather than sharing the
        // other string's -- the same choice the counted assign above already
        // makes. Sharing would be libstdc++'s own answer and is only ever
        // cheaper: an unshared copy is correct on its own terms, because the
        // only code that reads the count is the disposal that this side and
        // the guest both do the same way.
        const bool s_assign_s = sym == "__ZNSs6assignERKSs" || sym == "__ZNSsaSERKSs";
        const bool s_push = sym == "__ZNSs9push_backEc";
        const bool s_erase = sym == "__ZNSs5eraseEmm";
        const bool s_insert_cn = sym == "__ZNSs6insertEmPKcm";
        const bool s_insert_s = sym == "__ZNSs6insertEmRKSsmm";
        const bool s_resize = sym == "__ZNSs6resizeEmc";
        const bool s_replace = sym == "__ZNSs7replaceEmmPKcm" ||
                               sym == "__ZNSs15_M_replace_safeEmmPKcm";
        const bool s_mutate = sym == "__ZNSs9_M_mutateEmmm";
        const bool s_leak = sym == "__ZNSs12_M_leak_hardEv";
        const bool s_swap = sym == "__ZNSs4swapERSs";
        const bool s_ctor_cn = sym == "__ZNSsC1EPKcmRKSaIcE" || sym == "__ZNSsC2EPKcmRKSaIcE";
        // The substring constructor: a string made out of `n` characters of
        // another starting at `pos`. Its own arm because the source is a
        // string rather than a pointer and a length, and because npos for `n`
        // means "to the end" rather than a count.
        const bool s_ctor_sub = sym == "__ZNSsC1ERKSsmm" || sym == "__ZNSsC2ERKSsmm";
        // The counted forms above all have uncounted twins, and it is the
        // twins the apps here import: `+=`, `=` and the one-argument append,
        // assign, insert and replace take a NUL-terminated pointer and work
        // the length out themselves. Two apps between them want twelve of these
        // and none of the counted originals, which is what a translation unit
        // compiled without inlining leaves behind.
        const bool s_append_c0 = sym == "__ZNSs6appendEPKc" || sym == "__ZNSspLEPKc";
        const bool s_assign_c0 = sym == "__ZNSsaSEPKc";
        const bool s_insert_c0 = sym == "__ZNSs6insertEmPKc";
        const bool s_replace_c0 = sym == "__ZNSs7replaceEmmPKc";
        // Whole-string forms of the same three. insert(pos, str) and
        // replace(pos, n, str) take all of the other string rather than a
        // window into it, so there is no second pair of positions to read.
        const bool s_insert_s0 = sym == "__ZNSs6insertEmRKSs";
        const bool s_replace_s0 = sym == "__ZNSs7replaceEmmRKSs";
        const bool s_append_1c = sym == "__ZNSspLEc";
        const bool s_clear = sym == "__ZNSs5clearEv";
        // resize(n) is resize(n, char()), and the character it pads with is
        // the one the guest's own default argument would have supplied: a NUL,
        // not a space.
        const bool s_resize0 = sym == "__ZNSs6resizeEm";
        // replace over four iterators. A __gnu_cxx::__normal_iterator is a
        // char* with a class around it and is passed as that pointer, so all
        // four arrive as plain guest addresses -- the first two into this
        // string's own characters, which is what makes them a position and a
        // count once the representation is known.
        const bool s_replace_it =
            sym == "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_NS0_IPKcSsEES5_" ||
            sym == "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_S1_S1_" ||
            sym == "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_S2_S2_";
        // erase over a pair of them, which is the same arithmetic on the same
        // two pointers and answers an iterator rather than the string.
        const bool s_erase_it =
            sym == "__ZNSs5eraseEN9__gnu_cxx17__normal_iteratorIPcSsEES2_";
        // The non-const subscript, out of line for the same reason at() is: it
        // hands out a reference, and a reference into a representation another
        // string is sharing would let the guest write through to both. The
        // library calls _M_leak() before it answers and so does this.
        const bool s_index = sym == "__ZNSsixEm";
        const bool s_ctor_nc = sym == "__ZNSsC1EmcRKSaIcE" || sym == "__ZNSsC2EmcRKSaIcE";
        // The rest of the iterator forms the 1,346-app survey found: one
        // iterator to erase at or insert before, a range replaced by n copies
        // of a character or by a C string, and assignment of one character.
        const bool s_erase_1 = sym == "__ZNSs5eraseEN9__gnu_cxx17__normal_iteratorIPcSsEE";
        const bool s_insert_it = sym == "__ZNSs6insertEN9__gnu_cxx17__normal_iteratorIPcSsEEc";
        const bool s_replace_itn =
            sym == "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_mc";
        const bool s_replace_itc =
            sym == "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_PKc";
        // ...and by the whole of another string, which is the same range and
        // a std::string where the C string was.
        const bool s_replace_its =
            sym == "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_RKSs";
        const bool s_assign_1 = sym == "__ZNSsaSEc";
        if (s_append_cn || s_append_s || s_append_nc || s_assign_cn || s_assign_s ||
            s_push || s_erase || s_insert_cn || s_insert_s || s_resize || s_replace ||
            s_mutate || s_leak || s_swap || s_ctor_cn || s_ctor_sub ||
            s_append_c0 || s_assign_c0 || s_insert_c0 || s_replace_c0 ||
            s_insert_s0 || s_replace_s0 || s_append_1c || s_clear || s_resize0 ||
            s_replace_it || s_erase_it || s_index || s_ctor_nc || s_erase_1 || s_insert_it ||
            s_replace_itn || s_replace_itc || s_replace_its || s_assign_1) {
            uint32_t self = a.next();
            // libstdc++'s _M_set_leaked: a pointer into these characters is
            // loose, so the next copy clones instead of sharing. Every iterator
            // form of erase and insert does it before it answers. The shared
            // empty representation has no capacity and is never marked.
            auto sleak = [&](uint32_t s) {
                const uint32_t d = memory.read<uint32_t>(s);
                if (d >= 12 && memory.read<uint32_t>(d - 8)) memory.write<uint32_t>(d - 4, 0xFFFFFFFFu);
            };
            // n copies of one character, into an object that is still raw.
            if (s_ctor_nc) {
                uint32_t n = a.next();
                const char c = static_cast<char>(a.next());
                memory.write<uint32_t>(self, 0);
                if (!swrite(self, std::string(n, c))) return false;
                ret32(cpu, self);
                return true;
            }
            if (s_ctor_sub) {
                uint32_t from = a.next();
                uint32_t pos = a.next();
                uint32_t n = a.next();
                std::string src = stext(from);
                std::string text;
                if (pos <= src.size()) {
                    text = src.substr(pos, n == 0xFFFFFFFFu ? std::string::npos : n);
                }
                memory.write<uint32_t>(self, 0);
                if (!swrite(self, text)) return false;
                ret32(cpu, self);
                return true;
            }
            if (s_ctor_cn) {
                uint32_t src = a.next(), n = a.next();
                std::string text;
                if (src && memory.regionEnd(src) >= static_cast<uint64_t>(src) + n)
                    text.assign(reinterpret_cast<const char*>(memory.host(src)), n);
                memory.write<uint32_t>(self, 0);
                if (!swrite(self, text)) return false;
                ret32(cpu, self);
                return true;
            }
            if (s_swap) {
                uint32_t other = a.next();
                uint32_t mine = memory.read<uint32_t>(self);
                memory.write<uint32_t>(self, memory.read<uint32_t>(other));
                memory.write<uint32_t>(other, mine);
                return true;
            }
            // What adds to the end, which the whole string is not read out
            // and written back for; see GuestCowString::append. What is added
            // is read first: it may be the string itself, or part of it.
            if (s_append_cn || s_append_s || s_append_nc || s_append_c0 || s_append_1c || s_push) {
                std::string add;
                if (s_append_cn) {
                    const uint32_t src = a.next(), n = a.next();
                    if (src && memory.regionEnd(src) >= static_cast<uint64_t>(src) + n)
                        add.assign(reinterpret_cast<const char*>(memory.host(src)), n);
                } else if (s_append_s) {
                    add = stext(a.next());
                } else if (s_append_nc) {
                    const uint32_t n = a.next();
                    add.assign(n, static_cast<char>(a.next()));
                } else if (s_append_c0) {
                    // The same long leash the one-argument constructor takes,
                    // and for the same reason: what is appended to a string a
                    // character at a time is a name, but what is appended to
                    // one in a single call is often a whole document.
                    add = guestText(memory, a.next(), 1u << 20);
                } else {
                    add.assign(1, static_cast<char>(a.next()));
                }
                if (!GuestCowString<uint8_t>(memory, heap_)
                         .append(self, reinterpret_cast<const uint8_t*>(add.data()),
                                 static_cast<uint32_t>(add.size()))) {
                    if (err) *err = "out of guest heap growing a std::string";
                    return false;
                }
                ret32(cpu, self);
                return true;
            }
            std::string text = stext(self);
            if (s_leak) {
                // Handing the characters out to be written through. Unsharing
                // is only half of it: the negative refcount is how libstdc++
                // remembers afterwards that a pointer into these characters is
                // loose, and a copy taken later has to clone rather than share
                // because of it. The shared empty representation is the one
                // string this may not be done to, and no capacity is what
                // identifies it -- nothing can be written into it anyway.
                if (!swrite(self, text)) return false;
                uint32_t data = memory.read<uint32_t>(self);
                if (data >= 12 && memory.read<uint32_t>(data - 8))
                    memory.write<uint32_t>(data - 4, 0xFFFFFFFFu);
                ret32(cpu, self);
                return true;
            }
            // The same unsharing, and then the address of one character. A
            // position of exactly size() is the terminator, which the standard
            // allows to be read but not written; clamping past that is the
            // same choice at() makes a few lines above.
            if (s_index) {
                uint32_t pos = a.next();
                if (!swrite(self, text)) return false;
                uint32_t data = memory.read<uint32_t>(self);
                if (data >= 12 && memory.read<uint32_t>(data - 8))
                    memory.write<uint32_t>(data - 4, 0xFFFFFFFFu);
                if (!data) { ret32(cpu, 0); return true; }
                if (pos > text.size()) pos = static_cast<uint32_t>(text.size());
                ret32(cpu, data + pos);
                return true;
            }
            // erase(it) and insert(it, c): the position is where the iterator
            // points in this string's own characters, and the answer is an
            // iterator at the same position in what came back.
            if (s_erase_1 || s_insert_it) {
                const uint32_t data = memory.read<uint32_t>(self), it = a.next();
                if (!data || it < data || it - data > text.size()) {
                    if (err) *err = "std::string was given an iterator that does not point into it";
                    return false;
                }
                const uint32_t at = it - data;
                if (s_erase_1) {
                    if (at < text.size()) text.erase(at, 1);
                } else {
                    text.insert(text.begin() + at, static_cast<char>(a.next()));
                }
                if (!swrite(self, text)) return false;
                sleak(self);
                const uint32_t moved = memory.read<uint32_t>(self);
                ret32(cpu, moved ? moved + at : 0);
                return true;
            }
            if (s_assign_cn || s_insert_cn || s_replace) {
                uint32_t pos = 0, gone = 0;
                if (s_insert_cn) pos = a.next();
                if (s_replace) { pos = a.next(); gone = a.next(); }
                uint32_t src = a.next(), n = a.next();
                std::string add;
                if (src && memory.regionEnd(src) >= static_cast<uint64_t>(src) + n)
                    add.assign(reinterpret_cast<const char*>(memory.host(src)), n);
                if (s_assign_cn) text = add;
                else {
                    size_t at = std::min<size_t>(pos, text.size());
                    text.replace(at, s_replace ? sclamp(gone, at, text.size()) : 0, add);
                }
            } else if (s_assign_s || s_insert_s) {
                uint32_t pos = s_insert_s ? a.next() : 0;
                std::string add = stext(a.next());
                if (s_insert_s) {
                    uint32_t from = a.next(), n = a.next();
                    size_t start = std::min<size_t>(from, add.size());
                    add = add.substr(start, sclamp(n, start, add.size()));
                    text.insert(std::min<size_t>(pos, text.size()), add);
                } else {
                    text = add;
                }
            } else if (s_assign_c0 || s_insert_c0 || s_replace_c0) {
                uint32_t pos = 0, gone = 0;
                if (s_insert_c0) pos = a.next();
                if (s_replace_c0) { pos = a.next(); gone = a.next(); }
                // The long leash the appends above take.
                std::string add = guestText(memory, a.next(), 1u << 20);
                if (s_assign_c0) text = add;
                else {
                    size_t at = std::min<size_t>(pos, text.size());
                    text.replace(at, s_replace_c0 ? sclamp(gone, at, text.size()) : 0,
                                 add);
                }
            } else if (s_insert_s0 || s_replace_s0) {
                uint32_t pos = a.next();
                uint32_t gone = s_replace_s0 ? a.next() : 0;
                std::string add = stext(a.next());
                size_t at = std::min<size_t>(pos, text.size());
                text.replace(at, s_replace_s0 ? sclamp(gone, at, text.size()) : 0, add);
            } else if (s_erase_it) {
                // The same bounds check the iterator replace makes, for the
                // same reason: where the two point is the position and the
                // count, and a pair from another string would turn into an
                // enormous offset and erase the whole of this one.
                const uint32_t data = memory.read<uint32_t>(self);
                const uint32_t i1 = a.next(), i2 = a.next();
                if (!data || i1 < data || i2 < i1 ||
                    i1 - data > text.size() || i2 - data > text.size()) {
                    if (err) {
                        *err = "std::string::erase was given iterators that do "
                               "not point into this string";
                    }
                    return false;
                }
                const uint32_t at = i1 - data;
                text.erase(at, i2 - i1);
                if (!swrite(self, text)) return false;
                sleak(self);
                // An iterator to the character that took the erased one's
                // place, which is this string's own buffer after the write --
                // not the address the caller passed in, which swrite may have
                // moved.
                const uint32_t moved = memory.read<uint32_t>(self);
                ret32(cpu, moved ? moved + at : 0);
                return true;
            } else if (s_replace_it) {
                // Where the first two iterators point decides the position and
                // the count, so they have to be inside this string's own
                // characters before they mean anything. A pair from some other
                // string would otherwise be turned into an enormous offset and
                // replace the whole of this one.
                const uint32_t data = memory.read<uint32_t>(self);
                const uint32_t i1 = a.next(), i2 = a.next();
                const uint32_t k1 = a.next(), k2 = a.next();
                if (!data || i1 < data || i2 < i1 ||
                    i1 - data > text.size() || i2 - data > text.size()) {
                    if (err) {
                        *err = "std::string::replace was given iterators that do "
                               "not point into this string";
                    }
                    return false;
                }
                std::string add;
                if (k2 > k1 &&
                    memory.regionEnd(k1) >= static_cast<uint64_t>(k1) + (k2 - k1))
                    add.assign(reinterpret_cast<const char*>(memory.host(k1)), k2 - k1);
                text.replace(i1 - data, i2 - i1, add);
            } else if (s_replace_itn || s_replace_itc || s_replace_its) {
                const uint32_t data = memory.read<uint32_t>(self);
                const uint32_t i1 = a.next(), i2 = a.next();
                if (!data || i1 < data || i2 < i1 ||
                    i1 - data > text.size() || i2 - data > text.size()) {
                    if (err) *err = "std::string::replace was given iterators that do not point into it";
                    return false;
                }
                std::string add;
                if (s_replace_itn) {
                    const uint32_t n = a.next();
                    add.assign(n, static_cast<char>(a.next()));
                } else if (s_replace_its) {
                    // Read whole before anything is written, so that a string
                    // replacing part of itself reads what it was.
                    add = stext(a.next());
                } else {
                    add = guestText(memory, a.next(), 1u << 20);
                }
                text.replace(i1 - data, i2 - i1, add);
            } else if (s_assign_1) {
                text.assign(1, static_cast<char>(a.next()));
            } else if (s_clear) {
                text.clear();
            } else if (s_resize0) {
                text.resize(a.next(), '\0');
            } else if (s_erase) {
                uint32_t pos = a.next(), n = a.next();
                size_t at = std::min<size_t>(pos, text.size());
                text.erase(at, sclamp(n, at, text.size()));
            } else if (s_resize) {
                uint32_t n = a.next();
                text.resize(n, static_cast<char>(a.next()));
            } else {
                // _M_mutate makes room for a replacement the caller writes
                // itself, so what goes in the gap is whatever was there. Zeros
                // would be wrong twice over: the caller overwrites them, and a
                // shortened string would carry them into its new length.
                uint32_t pos = a.next(), gone = a.next(), added = a.next();
                size_t at = std::min<size_t>(pos, text.size());
                text.replace(at, sclamp(gone, at, text.size()), std::string(added, '\0'));
            }
            if (!swrite(self, text)) return false;
            ret32(cpu, self);
            return true;
        }
    }
    // Searching, which changes nothing and answers a position or npos.
    if (sym == "__ZNKSs4findEPKcmm" || sym == "__ZNKSs4findEcm" ||
        sym == "__ZNKSs5rfindEPKcmm" || sym == "__ZNKSs5rfindEcm") {
        const bool reverse = sym.find("rfind") != std::string::npos;
        const bool by_char = sym[sym.size() - 2] == 'c';
        std::string text = stext(a.next());
        std::string needle;
        uint32_t pos = 0;
        if (by_char) {
            needle.assign(1, static_cast<char>(a.next()));
            pos = a.next();
        } else {
            uint32_t src = a.next();
            pos = a.next();
            uint32_t n = a.next();
            if (src && memory.regionEnd(src) >= static_cast<uint64_t>(src) + n)
                needle.assign(reinterpret_cast<const char*>(memory.host(src)), n);
        }
        size_t at = reverse ? text.rfind(needle, pos) : text.find(needle, pos);
        ret32(cpu, at == std::string::npos ? 0xFFFFFFFFu : static_cast<uint32_t>(at));
        return true;
    }
    // substr returns a string by value, so the caller brings the room for it
    // in r0 and everything else has moved along one register.
    if (sym == "__ZNKSs6substrEmm") {
        uint32_t out = a.next();
        std::string text = stext(a.next());
        uint32_t pos = a.next(), n = a.next();
        size_t at = std::min<size_t>(pos, text.size());
        memory.write<uint32_t>(out, 0);
        if (!swrite(out, text.substr(at, sclamp(n, at, text.size())))) return false;
        ret32(cpu, out);
        return true;
    }
    // The searches whose needle counts itself, which are the ones these apps
    // actually import: find(const char*, pos) works the length out with
    // traits::length rather than being told it, and find(const string&, pos)
    // takes the whole of the other string. Separate from the block above
    // because the counted forms are told the needle's length and these three
    // are not -- and because `__ZNKSs4findEPKcm` ends in the same two letters
    // as `__ZNKSs4findEcm`, so the by-character test up there would read it as
    // a search for the character 'c'.
    //
    // The position comes from the guest as a 32-bit npos, and every one of
    // these hands it to the host's own search, where size_t is 64 bits. That
    // is not a truncation the other way round: 0xFFFFFFFF is larger than any
    // string this side can hold, so it clamps to the end exactly as the
    // guest's npos does, and the answer comes back through the same
    // narrowing every other search here uses.
    {
        const bool f_find_c0 = sym == "__ZNKSs4findEPKcm";
        const bool f_find_s = sym == "__ZNKSs4findERKSsm";
        const bool f_rfind_c0 = sym == "__ZNKSs5rfindEPKcm";
        // find_last_of is a search for any one of a set of characters, not for
        // the set as a run, so it cannot go through find/rfind above.
        const bool f_last_cn = sym == "__ZNKSs12find_last_ofEPKcmm";
        const bool f_last_c = sym == "__ZNKSs12find_last_ofEcm";
        // Its forward twin, which reads its arguments identically and differs
        // only in which end it searches from.
        const bool f_first_cn = sym == "__ZNKSs13find_first_ofEPKcmm";
        if (f_find_c0 || f_find_s || f_rfind_c0 || f_last_cn || f_last_c ||
            f_first_cn) {
            std::string text = stext(a.next());
            std::string needle;
            uint32_t pos = 0;
            if (f_last_c) {
                needle.assign(1, static_cast<char>(a.next()));
                pos = a.next();
            } else if (f_find_s) {
                needle = stext(a.next());
                pos = a.next();
            } else if (f_last_cn || f_first_cn) {
                const uint32_t src = a.next();
                pos = a.next();
                const uint32_t n = a.next();
                if (src && memory.regionEnd(src) >= static_cast<uint64_t>(src) + n)
                    needle.assign(reinterpret_cast<const char*>(memory.host(src)), n);
            } else {
                needle = gstr(a.next());
                pos = a.next();
            }
            size_t at;
            if (f_last_cn || f_last_c) at = text.find_last_of(needle, pos);
            else if (f_first_cn) at = text.find_first_of(needle, pos);
            else if (f_rfind_c0) at = text.rfind(needle, pos);
            else at = text.find(needle, pos);
            ret32(cpu, at == std::string::npos ? 0xFFFFFFFFu
                                               : static_cast<uint32_t>(at));
            return true;
        }
    }
    // compare(pos, n, const char*), which is compare(const char*) over a
    // window of this string rather than over the whole of it. A position past
    // the end is an out_of_range throw in the library and a stop here, because
    // the answer would otherwise be an ordering against characters that are
    // not there.
    if (sym == "__ZNKSs7compareEmmPKc") {
        const uint32_t self = a.next(), pos = a.next(), n = a.next();
        const std::string right = gstr(a.next());
        const std::string text = stext(self);
        if (pos > text.size()) {
            if (err) *err = "std::string::compare starts past the end";
            return false;
        }
        const size_t mine = sclamp(n, pos, text.size());
        const size_t theirs = right.size();
        int r = memcmp(text.data() + pos, right.data(), std::min(mine, theirs));
        ret32(cpu, static_cast<uint32_t>(
                       r ? r : static_cast<int32_t>(mine) - static_cast<int32_t>(theirs)));
        return true;
    }
    // The accessors, which are inline in every header and out of line in the
    // one translation unit that was compiled without inlining. Each of them is
    // a read of the header the layout above describes and nothing else, so
    // they share one arm: what separates them is only which word comes back.
    //
    // A representation that is not mapped stops the run rather than answering
    // zero. Zero is a plausible length and a plausible pointer, and a guest
    // handed one goes on to read characters from address zero -- which is the
    // difference between a bridge that says what went wrong and one that
    // moves the crash somewhere with no relation to it.
    {
        const bool c_size = sym == "__ZNKSs4sizeEv" || sym == "__ZNKSs6lengthEv";
        const bool c_empty = sym == "__ZNKSs5emptyEv";
        // c_str(), data() and _M_data() are the same pointer, and _M_ibegin()
        // is that pointer as a const_iterator -- which in this implementation
        // is the pointer itself.
        const bool c_data = sym == "__ZNKSs5c_strEv" || sym == "__ZNKSs4dataEv" ||
                            sym == "__ZNKSs7_M_dataEv" || sym == "__ZNKSs9_M_ibeginEv";
        const bool c_end = sym == "__ZNKSs7_M_iendEv";
        const bool c_index = sym == "__ZNKSsixEm";
        if (c_size || c_empty || c_data || c_end || c_index) {
            const uint32_t self = a.next();
            uint32_t len = 0;
            const uint32_t data = sread(self, &len);
            if (!data) {
                // Named, and with the word that was read: "not mapped" alone
                // does not separate a string whose representation was freed
                // from one that was never constructed at all, and those are
                // different bugs. A zero here is the second -- an object the
                // guest zeroed and whose constructor did not run.
                if (err) {
                    char why[160];
                    snprintf(why, sizeof why,
                             "%s on a string at %#x whose data word is %#x, "
                             "which is %s", sym.c_str(), self,
                             self ? memory.read<uint32_t>(self) : 0,
                             self && memory.read<uint32_t>(self)
                                 ? "not a mapped representation"
                                 : "null -- the string was never constructed");
                    *err = why;
                }
                return false;
            }
            if (c_size) {
                ret32(cpu, len);
            } else if (c_empty) {
                ret32(cpu, len == 0 ? 1u : 0u);
            } else if (c_data) {
                ret32(cpu, data);
            } else if (c_end) {
                ret32(cpu, data + len);
            } else {
                // The const subscript leaks nothing: it is a read, so the
                // characters may stay shared. Position size() is the
                // terminator, which the standard lets a const subscript read.
                uint32_t pos = a.next();
                ret32(cpu, data + (pos > len ? len : pos));
            }
            return true;
        }
    }
    // The representation itself, which a guest reaches directly when the
    // header code that would have done it was not inlined. `this` is the
    // twelve-byte header rather than the string, so there is no data pointer
    // to walk back from -- the same convention _Rep::_M_destroy above already
    // arrives on.
    //
    // The shared empty representation is the one _Rep two of these have to
    // recognise, because it is static storage rather than a heap block: the
    // library tests for it by address and so must this. Its address is the
    // symbol this side bound for the guest, and a guest that carries its own
    // copy of libstdc++ never asks any of this in the first place.
    {
        const bool r_create = sym == "__ZNSs4_Rep9_S_createEmmRKSaIcE";
        const bool r_refdata = sym == "__ZNSs4_Rep10_M_refdataEv";
        const bool r_setlen = sym == "__ZNSs4_Rep26_M_set_length_and_sharableEm";
        const bool r_dispose = sym == "__ZNSs4_Rep10_M_disposeERKSaIcE";
        const bool r_empty = sym == "__ZNSs12_S_empty_repEv";
        // _Alloc_hider is the string's one member: a char* with an empty
        // allocator hidden in the same object, so constructing one is storing
        // the pointer and `this` is the string itself.
        const bool r_hider = sym == "__ZNSs12_Alloc_hiderC1EPcRKSaIcE" ||
                             sym == "__ZNSs12_Alloc_hiderC2EPcRKSaIcE";
        if (r_create || r_refdata || r_setlen || r_dispose || r_empty || r_hider) {
            if (r_hider) {
                const uint32_t self = a.next(), p = a.next();
                memory.write<uint32_t>(self, p);
                ret32(cpu, self);
                return true;
            }
            const uint32_t empty_rep =
                objc.boundDataSymbol("__ZNSs4_Rep20_S_empty_rep_storageE");
            // One made for the guest when it imported the function and not
            // the storage; see ObjCBridge::emptyStringRep.
            if (r_empty) {
                const uint32_t rep = objc.emptyStringRep();
                if (!rep) {
                    if (err) *err = "out of guest memory for std::string's empty representation";
                    return false;
                }
                ret32(cpu, rep);
                return true;
            }
            if (r_create) {
                // _S_create's own growth rule, which is the whole reason it is
                // a function rather than an allocation, is libstdcxxCapacity:
                // a loop of appends reallocates a logarithmic number of times
                // rather than once per character. What is written into the header is
                // what was really allocated, because the guest's inlined half
                // decides whether it may write in place by reading it.
                const uint32_t asked = a.next();
                const uint32_t want = libstdcxxCapacity(asked, a.next(), 1);
                const uint32_t rep = heap_.alloc(12 + want + 1);
                if (!rep) {
                    if (err) *err = "out of guest heap building a std::string";
                    return false;
                }
                // Capacity and refcount only. _S_create leaves the length
                // alone: its caller sets it once it knows how many characters
                // it actually copied, through _M_set_length_and_sharable.
                memory.write<uint32_t>(rep + 4, want);
                memory.write<uint32_t>(rep + 8, 0);
                ret32(cpu, rep);
                return true;
            }
            const uint32_t rep = a.next();
            if (r_refdata) {
                ret32(cpu, rep + 12);
                return true;
            }
            // Neither of the two below may touch the shared empty
            // representation: it is static storage every default-constructed
            // string points at, and the library tests for it by address before
            // it writes anything. Its address is the symbol this side bound --
            // and when this guest did not import that symbol, no capacity is
            // what identifies it, which is the same test _M_leak_hard above
            // already makes for the same object.
            const bool shared_empty =
                !rep || (empty_rep ? rep == empty_rep : memory.read<uint32_t>(rep + 4) == 0);
            if (r_setlen) {
                const uint32_t n = a.next();
                if (!shared_empty) {
                    memory.write<uint32_t>(rep + 8, 0);
                    memory.write<uint32_t>(rep, n);
                    memory.write<uint8_t>(rep + 12 + n, 0);
                }
                return true;
            }
            // _M_dispose, which unlike _M_destroy above has not yet decided
            // anything: it is the code that decrements the refcount, and it
            // frees only when the count it took away was the last. Zero means
            // one owner, so a count of zero going in is the sole owner going
            // out.
            if (!shared_empty) {
                const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
                memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
                if (refs <= 0) heap_.free(rep);
            }
            return true;
        }
    }
    // _S_copy_chars, which is the library's own memcpy for characters: a
    // destination and a half-open range rather than a length. Both iterator
    // forms are here because __gnu_cxx::__normal_iterator is a pointer with a
    // class around it and arrives as the pointer.
    //
    // Copied through a buffer on this side rather than byte by byte, because
    // the range is allowed to overlap the destination -- _M_replace_safe
    // shuffles characters inside one representation with it.
    if (sym == "__ZNSs13_S_copy_charsEPcPKcS1_" ||
        sym == "__ZNSs13_S_copy_charsEPcN9__gnu_cxx17__normal_iteratorIS_SsEES2_") {
        const uint32_t dst = a.next(), k1 = a.next(), k2 = a.next();
        if (k2 < k1) {
            if (err) *err = "std::string::_S_copy_chars was given a range that is not one";
            return false;
        }
        const uint32_t n = k2 - k1;
        if (n) {
            const uint8_t* from = range(k1, n);
            if (overflow) return bail("std::string::_S_copy_chars");
            std::string held(reinterpret_cast<const char*>(from), n);
            uint8_t* to = range(dst, n);
            if (overflow) return bail("std::string::_S_copy_chars");
            memcpy(to, held.data(), n);
        }
        return true;
    }
    // The length check a string makes before it grows, which throws
    // length_error and otherwise does nothing at all. The number it checks
    // against is _Rep::_S_max_size, the same arithmetic bindDataSymbols writes
    // into that variable for a guest that reads it directly.
    if (sym == "__ZNKSs15_M_check_lengthEmmPKc") {
        const uint32_t self = a.next(), gone = a.next(), added = a.next();
        const uint32_t what = a.next();
        constexpr uint32_t kMaxSize = ((0xFFFFFFFFu - 12) - 1) / 4;
        uint32_t len = 0;
        if (!sread(self, &len)) {
            if (err) *err = "std::string::_M_check_length on a string that is not mapped";
            return false;
        }
        if (kMaxSize - (len - std::min(len, gone)) < added) {
            if (err) {
                *err = "the guest asked a std::string to hold more than it can: " +
                       gstr(what);
            }
            return false;
        }
        return true;
    }
    // ---- the standard exception classes
    //
    // std::exception and the four below it are eight bytes at most: a vptr,
    // and for the two that carry a message a single pointer to characters. The
    // characters have a twelve-byte header in front of them holding a length,
    // a capacity and a refcount, with zero meaning one owner -- which is the
    // same header the std::string above uses, and not by coincidence.
    // libstdc++ makes the member a std::string outright; libc++abi makes it a
    // __libcpp_refstring, whose _Rep_base is those same three words in that
    // same order and whose destructor frees when the count it took away was
    // zero. So one model serves both, and swrite/sread are it, applied four
    // bytes into the object instead of at its start.
    //
    // The vptr is this side's to write, and that is the whole reason these are
    // here rather than left to the guest: `throw std::runtime_error(s)` is a
    // call to a constructor the app imports, and the vtable that constructor
    // stores is named only inside the library. A guest that catches its own
    // throw then calls what() through that vptr, so the slots have to be
    // branchable -- see ObjCBridge::cxxRuntimeSymbol, which builds the table
    // out of traps back into this file.
    //
    // Each name is spelled out rather than taken apart with arithmetic on the
    // mangling, because a symbol this file does not contain as a literal is a
    // symbol nothing can find: tools/census.py reads these chains to say what
    // is answered, and a family that works but reads as a gap is a family
    // somebody implements twice.
    {
        enum { kExcPlain, kExcCstr, kExcCxxStr, kExcGnuStr, kExcCopy,
               kExcDtor, kExcDelete, kExcAssign, kExcWhat };
        struct ExcEntry {
            const char* sym;
            uint8_t cls;
            uint8_t op;
        };
        // cls indexes kExcClass below. The two message-less classes answer
        // what() with a fixed string, which is what both libraries answer.
        struct ExcClass {
            const char* vtable;
            const char* fixed_what;
        };
        static constexpr ExcClass kExcClass[] = {
            {"__ZTVSt9exception", "std::exception"},
            {"__ZTVSt9bad_alloc", "std::bad_alloc"},
            {"__ZTVSt13runtime_error", nullptr},
            {"__ZTVSt11logic_error", nullptr},
            {"__ZTVSt12out_of_range", nullptr},
            {"__ZTVSt8bad_cast", "std::bad_cast"},
            {"__ZTVSt10bad_typeid", "std::bad_typeid"},
            {"__ZTVSt13bad_exception", "std::bad_exception"},
            {"__ZTVSt16invalid_argument", nullptr},
            {"__ZTVSt12length_error", nullptr},
            {"__ZTVSt12domain_error", nullptr},
            {"__ZTVSt11range_error", nullptr},
            {"__ZTVSt14overflow_error", nullptr},
            {"__ZTVSt15underflow_error", nullptr},
            {"__ZTVNSt8ios_base7failureE", nullptr},
        };
        static constexpr ExcEntry kExcEntries[] = {
            {"__ZNSt9exceptionC1Ev", 0, kExcPlain},
            {"__ZNSt9exceptionC2Ev", 0, kExcPlain},
            {"__ZNSt9exceptionD0Ev", 0, kExcDelete},
            {"__ZNSt9exceptionD1Ev", 0, kExcDtor},
            {"__ZNSt9exceptionD2Ev", 0, kExcDtor},
            {"__ZNKSt9exception4whatEv", 0, kExcWhat},
            {"__ZNSt9bad_allocC1Ev", 1, kExcPlain},
            {"__ZNSt9bad_allocC2Ev", 1, kExcPlain},
            {"__ZNSt9bad_allocD0Ev", 1, kExcDelete},
            {"__ZNSt9bad_allocD1Ev", 1, kExcDtor},
            {"__ZNSt9bad_allocD2Ev", 1, kExcDtor},
            {"__ZNKSt9bad_alloc4whatEv", 1, kExcWhat},
            {"__ZNSt13runtime_errorC1EPKc", 2, kExcCstr},
            {"__ZNSt13runtime_errorC2EPKc", 2, kExcCstr},
            {"__ZNSt13runtime_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 2, kExcCxxStr},
            {"__ZNSt13runtime_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 2, kExcCxxStr},
            {"__ZNSt13runtime_errorC1ERKSs", 2, kExcGnuStr},
            {"__ZNSt13runtime_errorC2ERKSs", 2, kExcGnuStr},
            {"__ZNSt13runtime_errorC1ERKS_", 2, kExcCopy},
            {"__ZNSt13runtime_errorC2ERKS_", 2, kExcCopy},
            {"__ZNSt13runtime_errorD0Ev", 2, kExcDelete},
            {"__ZNSt13runtime_errorD1Ev", 2, kExcDtor},
            {"__ZNSt13runtime_errorD2Ev", 2, kExcDtor},
            {"__ZNSt13runtime_erroraSERKS_", 2, kExcAssign},
            {"__ZNKSt13runtime_error4whatEv", 2, kExcWhat},
            {"__ZNSt11logic_errorC1EPKc", 3, kExcCstr},
            {"__ZNSt11logic_errorC2EPKc", 3, kExcCstr},
            {"__ZNSt11logic_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 3, kExcCxxStr},
            {"__ZNSt11logic_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 3, kExcCxxStr},
            {"__ZNSt11logic_errorC1ERKSs", 3, kExcGnuStr},
            {"__ZNSt11logic_errorC2ERKSs", 3, kExcGnuStr},
            {"__ZNSt11logic_errorC1ERKS_", 3, kExcCopy},
            {"__ZNSt11logic_errorC2ERKS_", 3, kExcCopy},
            {"__ZNSt11logic_errorD0Ev", 3, kExcDelete},
            {"__ZNSt11logic_errorD1Ev", 3, kExcDtor},
            {"__ZNSt11logic_errorD2Ev", 3, kExcDtor},
            {"__ZNSt11logic_erroraSERKS_", 3, kExcAssign},
            {"__ZNKSt11logic_error4whatEv", 3, kExcWhat},
            {"__ZNSt12out_of_rangeC1EPKc", 4, kExcCstr},
            {"__ZNSt12out_of_rangeC2EPKc", 4, kExcCstr},
            {"__ZNSt12out_of_rangeC1ERKSs", 4, kExcGnuStr},
            {"__ZNSt12out_of_rangeC2ERKSs", 4, kExcGnuStr},
            {"__ZNSt12out_of_rangeD0Ev", 4, kExcDelete},
            {"__ZNSt12out_of_rangeD1Ev", 4, kExcDtor},
            {"__ZNSt12out_of_rangeD2Ev", 4, kExcDtor},
            {"__ZNKSt12out_of_range4whatEv", 4, kExcWhat},
            {"__ZNSt8bad_castC1Ev", 5, kExcPlain},
            {"__ZNSt8bad_castC2Ev", 5, kExcPlain},
            {"__ZNSt8bad_castD0Ev", 5, kExcDelete},
            {"__ZNSt8bad_castD1Ev", 5, kExcDtor},
            {"__ZNSt8bad_castD2Ev", 5, kExcDtor},
            {"__ZNKSt8bad_cast4whatEv", 5, kExcWhat},
            {"__ZNSt10bad_typeidC1Ev", 6, kExcPlain},
            {"__ZNSt10bad_typeidC2Ev", 6, kExcPlain},
            {"__ZNSt10bad_typeidD0Ev", 6, kExcDelete},
            {"__ZNSt10bad_typeidD1Ev", 6, kExcDtor},
            {"__ZNSt10bad_typeidD2Ev", 6, kExcDtor},
            {"__ZNKSt10bad_typeid4whatEv", 6, kExcWhat},
            {"__ZNSt13bad_exceptionC1Ev", 7, kExcPlain},
            {"__ZNSt13bad_exceptionC2Ev", 7, kExcPlain},
            {"__ZNSt13bad_exceptionD0Ev", 7, kExcDelete},
            {"__ZNSt13bad_exceptionD1Ev", 7, kExcDtor},
            {"__ZNSt13bad_exceptionD2Ev", 7, kExcDtor},
            {"__ZNKSt13bad_exception4whatEv", 7, kExcWhat},
            {"__ZNSt16invalid_argumentC1EPKc", 8, kExcCstr},
            {"__ZNSt16invalid_argumentC2EPKc", 8, kExcCstr},
            {"__ZNSt16invalid_argumentC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 8, kExcCxxStr},
            {"__ZNSt16invalid_argumentC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 8, kExcCxxStr},
            {"__ZNSt16invalid_argumentC1ERKSs", 8, kExcGnuStr},
            {"__ZNSt16invalid_argumentC2ERKSs", 8, kExcGnuStr},
            {"__ZNSt16invalid_argumentC1ERKS_", 8, kExcCopy},
            {"__ZNSt16invalid_argumentC2ERKS_", 8, kExcCopy},
            {"__ZNSt16invalid_argumentD0Ev", 8, kExcDelete},
            {"__ZNSt16invalid_argumentD1Ev", 8, kExcDtor},
            {"__ZNSt16invalid_argumentD2Ev", 8, kExcDtor},
            {"__ZNSt16invalid_argumentaSERKS_", 8, kExcAssign},
            {"__ZNSt12length_errorC1EPKc", 9, kExcCstr},
            {"__ZNSt12length_errorC2EPKc", 9, kExcCstr},
            {"__ZNSt12length_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 9, kExcCxxStr},
            {"__ZNSt12length_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 9, kExcCxxStr},
            {"__ZNSt12length_errorC1ERKSs", 9, kExcGnuStr},
            {"__ZNSt12length_errorC2ERKSs", 9, kExcGnuStr},
            {"__ZNSt12length_errorC1ERKS_", 9, kExcCopy},
            {"__ZNSt12length_errorC2ERKS_", 9, kExcCopy},
            {"__ZNSt12length_errorD0Ev", 9, kExcDelete},
            {"__ZNSt12length_errorD1Ev", 9, kExcDtor},
            {"__ZNSt12length_errorD2Ev", 9, kExcDtor},
            {"__ZNSt12length_erroraSERKS_", 9, kExcAssign},
            {"__ZNSt12domain_errorC1EPKc", 10, kExcCstr},
            {"__ZNSt12domain_errorC2EPKc", 10, kExcCstr},
            {"__ZNSt12domain_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 10, kExcCxxStr},
            {"__ZNSt12domain_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 10, kExcCxxStr},
            {"__ZNSt12domain_errorC1ERKSs", 10, kExcGnuStr},
            {"__ZNSt12domain_errorC2ERKSs", 10, kExcGnuStr},
            {"__ZNSt12domain_errorC1ERKS_", 10, kExcCopy},
            {"__ZNSt12domain_errorC2ERKS_", 10, kExcCopy},
            {"__ZNSt12domain_errorD0Ev", 10, kExcDelete},
            {"__ZNSt12domain_errorD1Ev", 10, kExcDtor},
            {"__ZNSt12domain_errorD2Ev", 10, kExcDtor},
            {"__ZNSt12domain_erroraSERKS_", 10, kExcAssign},
            {"__ZNSt11range_errorC1EPKc", 11, kExcCstr},
            {"__ZNSt11range_errorC2EPKc", 11, kExcCstr},
            {"__ZNSt11range_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 11, kExcCxxStr},
            {"__ZNSt11range_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 11, kExcCxxStr},
            {"__ZNSt11range_errorC1ERKSs", 11, kExcGnuStr},
            {"__ZNSt11range_errorC2ERKSs", 11, kExcGnuStr},
            {"__ZNSt11range_errorC1ERKS_", 11, kExcCopy},
            {"__ZNSt11range_errorC2ERKS_", 11, kExcCopy},
            {"__ZNSt11range_errorD0Ev", 11, kExcDelete},
            {"__ZNSt11range_errorD1Ev", 11, kExcDtor},
            {"__ZNSt11range_errorD2Ev", 11, kExcDtor},
            {"__ZNSt11range_erroraSERKS_", 11, kExcAssign},
            {"__ZNSt14overflow_errorC1EPKc", 12, kExcCstr},
            {"__ZNSt14overflow_errorC2EPKc", 12, kExcCstr},
            {"__ZNSt14overflow_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 12, kExcCxxStr},
            {"__ZNSt14overflow_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 12, kExcCxxStr},
            {"__ZNSt14overflow_errorC1ERKSs", 12, kExcGnuStr},
            {"__ZNSt14overflow_errorC2ERKSs", 12, kExcGnuStr},
            {"__ZNSt14overflow_errorC1ERKS_", 12, kExcCopy},
            {"__ZNSt14overflow_errorC2ERKS_", 12, kExcCopy},
            {"__ZNSt14overflow_errorD0Ev", 12, kExcDelete},
            {"__ZNSt14overflow_errorD1Ev", 12, kExcDtor},
            {"__ZNSt14overflow_errorD2Ev", 12, kExcDtor},
            {"__ZNSt14overflow_erroraSERKS_", 12, kExcAssign},
            {"__ZNSt15underflow_errorC1EPKc", 13, kExcCstr},
            {"__ZNSt15underflow_errorC2EPKc", 13, kExcCstr},
            {"__ZNSt15underflow_errorC1ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 13, kExcCxxStr},
            {"__ZNSt15underflow_errorC2ERKNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEE", 13, kExcCxxStr},
            {"__ZNSt15underflow_errorC1ERKSs", 13, kExcGnuStr},
            {"__ZNSt15underflow_errorC2ERKSs", 13, kExcGnuStr},
            {"__ZNSt15underflow_errorC1ERKS_", 13, kExcCopy},
            {"__ZNSt15underflow_errorC2ERKS_", 13, kExcCopy},
            {"__ZNSt15underflow_errorD0Ev", 13, kExcDelete},
            {"__ZNSt15underflow_errorD1Ev", 13, kExcDtor},
            {"__ZNSt15underflow_errorD2Ev", 13, kExcDtor},
            {"__ZNSt15underflow_erroraSERKS_", 13, kExcAssign},
            // ios_base::failure is libstdc++ 4.2's exception with a message,
            // the same eight bytes as runtime_error: a vptr and a string.
            {"__ZNSt8ios_base7failureC1ERKSs", 14, kExcGnuStr},
            {"__ZNSt8ios_base7failureC2ERKSs", 14, kExcGnuStr},
            {"__ZNSt8ios_base7failureD0Ev", 14, kExcDelete},
            {"__ZNSt8ios_base7failureD1Ev", 14, kExcDtor},
            {"__ZNSt8ios_base7failureD2Ev", 14, kExcDtor},
            {"__ZNKSt8ios_base7failure4whatEv", 14, kExcWhat},
        };
        // Looked up rather than compared one after another: every libstdc++
        // name that enters the chain at this case passes here on its way to
        // its own arm, and 142 comparisons with a strlen in each were most of
        // what such a call cost. Made once; a name listed twice keeps its
        // first row, as the walk it replaces did.
        static const std::unordered_map<std::string_view, const ExcEntry*>* const kExcByName = [] {
            auto* by_name = new std::unordered_map<std::string_view, const ExcEntry*>();
            for (const ExcEntry& e : kExcEntries) by_name->emplace(e.sym, &e);
            return by_name;
        }();
        const auto exc_at = kExcByName->find(std::string_view(sym.str()));
        const ExcEntry* hit = exc_at == kExcByName->end() ? nullptr : exc_at->second;
        if (hit) {
            const ExcClass& cls = kExcClass[hit->cls];
            // The message lives four bytes in, and every entry that touches it
            // reaches it through the same two helpers the std::string above
            // uses -- so a message is a string with one owner, shared when the
            // exception is copied and freed by the last owner to go.
            const uint32_t self = a.next();
            const uint32_t slot = self + 4;
            auto release = [&](uint32_t at) {
                const uint32_t data = at ? memory.read<uint32_t>(at) : 0;
                if (data < 12 || memory.regionEnd(data - 12) < data) return;
                const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(data - 4));
                if (refs > 0) memory.write<uint32_t>(data - 4, static_cast<uint32_t>(refs - 1));
                else heap_.free(data - 12);
            };
            // Copying an exception shares its message and counts the new
            // owner, which is what both libraries do: libc++abi's refstring
            // copy constructor is an atomic increment and nothing else.
            auto share = [&](uint32_t to, uint32_t from) -> bool {
                const uint32_t data = from ? memory.read<uint32_t>(from) : 0;
                if (data < 12 || memory.regionEnd(data - 12) < data) {
                    memory.write<uint32_t>(to, 0);
                    return swrite(to, std::string());
                }
                const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(data - 4));
                if (refs < 0) {
                    // Handed out for writing, so it has to be cloned. Only a
                    // libstdc++ message can be in this state -- its member is
                    // a real std::string -- and cloning is what that string's
                    // own copy constructor would do.
                    const std::string held = stext(from);
                    memory.write<uint32_t>(to, 0);
                    return swrite(to, held);
                }
                memory.write<uint32_t>(data - 4, static_cast<uint32_t>(refs + 1));
                memory.write<uint32_t>(to, data);
                return true;
            };
            // A libc++ std::string by reference, whose twelve bytes are the
            // long/short union the block near the top of this file explains.
            auto cxxstr = [&](uint32_t p) -> std::string {
                if (!p || memory.regionEnd(p) < static_cast<uint64_t>(p) + 12) return {};
                const bool is_long = (memory.read<uint8_t>(p) & 1) != 0;
                const uint32_t n = is_long ? memory.read<uint32_t>(p + 4)
                                           : (memory.read<uint8_t>(p) >> 1);
                const uint32_t at = is_long ? memory.read<uint32_t>(p + 8) : p + 1;
                if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + n) return {};
                return std::string(reinterpret_cast<const char*>(memory.host(at)), n);
            };
            const uint32_t vtable = objc.cxxRuntimeSymbol(cls.vtable);
            if (hit->op == kExcWhat) {
                if (!cls.fixed_what) {
                    ret32(cpu, memory.read<uint32_t>(slot));
                    return true;
                }
                // The fixed answers are guest memory of their own, kept for
                // the session: what() promises a pointer that outlives the
                // call, and both libraries answer with a literal in the
                // library's own image.
                uint32_t& at = cxx_what_[cls.fixed_what];
                if (!at) {
                    const uint32_t n = static_cast<uint32_t>(strlen(cls.fixed_what)) + 1;
                    at = heap_.alloc(n);
                    if (!at) {
                        if (err) *err = "out of guest heap for std::exception::what()";
                        return false;
                    }
                    memory.writeBytes(at, cls.fixed_what, n);
                }
                ret32(cpu, at);
                return true;
            }
            if (hit->op == kExcDtor || hit->op == kExcDelete) {
                if (cls.fixed_what == nullptr) release(slot);
                // The deleting destructor is the one a `delete e` on a base
                // pointer reaches, and the delete is its own second half.
                if (hit->op == kExcDelete) heap_.free(self);
                return true;
            }
            if (hit->op == kExcAssign) {
                const uint32_t other = a.next();
                if (self != other) {
                    release(slot);
                    if (!share(slot, other + 4)) return false;
                }
                ret32(cpu, self);
                return true;
            }
            // Everything left is a constructor, and the object is raw: the
            // vptr goes in first and the message slot is cleared before
            // anything reads it as a pointer.
            if (!vtable) {
                if (err) {
                    *err = std::string("no vtable could be built for ") + cls.vtable;
                }
                return false;
            }
            memory.write<uint32_t>(self, vtable + 8);
            if (hit->op == kExcCopy) {
                const uint32_t other = a.next();
                if (!share(slot, other + 4)) return false;
                ret32(cpu, self);
                return true;
            }
            if (cls.fixed_what == nullptr) {
                std::string what;
                if (hit->op == kExcCstr) what = guestText(memory, a.next(), 1u << 16);
                else if (hit->op == kExcCxxStr) what = cxxstr(a.next());
                else if (hit->op == kExcGnuStr) what = stext(a.next());
                memory.write<uint32_t>(slot, 0);
                if (!swrite(slot, what)) return false;
            }
            ret32(cpu, self);
            return true;
        }
    }
