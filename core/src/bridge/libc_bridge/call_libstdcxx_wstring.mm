// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libstdc++'s std::wstring, the wide C string functions, and std::string's iterators.
    // std::wstring, which is the std::string above with a wider character.
    //
    // Checked rather than assumed. The header libstdc++ keeps in front of the
    // characters is three words -- length, capacity, refcount -- and not one
    // of them depends on the character type, so the only thing that could move
    // the characters is padding for a wider alignment, and a four-byte wchar_t
    // aligns exactly as a size_type does. A guest settles it in its own code:
    // its inlined ~wstring loads the string's pointer, subtracts twelve,
    // compares that against
    // __ZNSbIwSt11char_traitsIwESaIwEE4_Rep20_S_empty_rep_storageE, and then
    // does its atomic decrement four bytes below the pointer. So the header is
    // twelve bytes, the refcount is the last of them, and the destroy happens
    // when the count taken away was zero -- one owner -- which is the narrow
    // string's convention unchanged.
    //
    // What does change is the unit. A length and a capacity here are counts of
    // characters and not of bytes, so every allocation is 12 + (n + 1) * 4 and
    // every walk has a stride of four.
    {
        const bool w_ctor_c = sym == "__ZNSbIwSt11char_traitsIwESaIwEEC1EPKwRKS1_" ||
                              sym == "__ZNSbIwSt11char_traitsIwESaIwEEC2EPKwRKS1_";
        const bool w_ctor_copy = sym == "__ZNSbIwSt11char_traitsIwESaIwEEC1ERKS2_" ||
                                 sym == "__ZNSbIwSt11char_traitsIwESaIwEEC2ERKS2_";
        const bool w_dtor = sym == "__ZNSbIwSt11char_traitsIwESaIwEED1Ev" ||
                            sym == "__ZNSbIwSt11char_traitsIwESaIwEED2Ev";
        const bool w_destroy =
            sym == "__ZNSbIwSt11char_traitsIwESaIwEE4_Rep10_M_destroyERKS1_";
        const bool w_append_cn = sym == "__ZNSbIwSt11char_traitsIwESaIwEE6appendEPKwm";
        const bool w_assign_cn = sym == "__ZNSbIwSt11char_traitsIwESaIwEE6assignEPKwm";
        const bool w_assign_s = sym == "__ZNSbIwSt11char_traitsIwESaIwEE6assignERKS2_";
        const bool w_mutate = sym == "__ZNSbIwSt11char_traitsIwESaIwEE9_M_mutateEmmm";
        const bool w_leak = sym == "__ZNSbIwSt11char_traitsIwESaIwEE12_M_leak_hardEv";
        const bool w_end = sym == "__ZNSbIwSt11char_traitsIwESaIwEE3endEv";
        const bool w_find_cn = sym == "__ZNKSbIwSt11char_traitsIwESaIwEE4findEPKwmm";
        const bool w_find_c = sym == "__ZNKSbIwSt11char_traitsIwESaIwEE4findEwm";
        const bool w_substr = sym == "__ZNKSbIwSt11char_traitsIwESaIwEE6substrEmm";
        const bool w_cmp_c = sym == "__ZNKSbIwSt11char_traitsIwESaIwEE7compareEPKw";
        const bool w_cmp_s = sym == "__ZNKSbIwSt11char_traitsIwESaIwEE7compareERKS2_";
        // The rest of it, from the 1,346-app survey: what reads, what writes
        // through a pointer it hands out, what changes the characters, the
        // iterator forms, and the representation's own disposal.
        const bool w_dispose = sym == "__ZNSbIwSt11char_traitsIwESaIwEE4_Rep10_M_disposeERKS1_";
        const bool w_copy_chars = sym == "__ZNSbIwSt11char_traitsIwESaIwEE13_S_copy_charsEPwPKwS5_" ||
                                  sym == "__ZNSbIwSt11char_traitsIwESaIwEE13_S_copy_charsEPwS3_S3_" ||
                                  // ...and over the string's two iterators,
                                  // each a pointer with a class around it
                                  // that arrives as the pointer.
                                  sym == "__ZNSbIwSt11char_traitsIwESaIwEE13_S_copy_charsEPwN9__gnu_cxx17__normal_iteratorIS3_S2_EES6_" ||
                                  sym == "__ZNSbIwSt11char_traitsIwESaIwEE13_S_copy_charsEPwN9__gnu_cxx17__normal_iteratorIPKwS2_EES8_";
        const bool w_hider = sym == "__ZNSbIwSt11char_traitsIwESaIwEE12_Alloc_hiderC1EPwRKS1_";
        const bool w_ctor0 = sym == "__ZNSbIwSt11char_traitsIwESaIwEEC1Ev" || sym == "__ZNSbIwSt11char_traitsIwESaIwEEC2Ev";
        const bool w_reads = sym == "__ZNKSbIwSt11char_traitsIwESaIwEE5c_strEv" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE4dataEv" ||
                             sym == "__ZNKSbIwSt11char_traitsIwESaIwEE5beginEv" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE3endEv" ||
                             sym == "__ZNKSbIwSt11char_traitsIwESaIwEE7_M_iendEv" ||
                             sym == "__ZNKSbIwSt11char_traitsIwESaIwEE6lengthEv" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE4sizeEv" ||
                             sym == "__ZNKSbIwSt11char_traitsIwESaIwEE5emptyEv" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE8max_sizeEv" ||
                             sym == "__ZNKSbIwSt11char_traitsIwESaIwEEixEm" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE2atEm";
        const bool w_hands = sym == "__ZNSbIwSt11char_traitsIwESaIwEEixEm" || sym == "__ZNSbIwSt11char_traitsIwESaIwEE2atEm" || sym == "__ZNSbIwSt11char_traitsIwESaIwEE5beginEv";
        const bool w_changes = sym == "__ZNSbIwSt11char_traitsIwESaIwEE5clearEv" || sym == "__ZNSbIwSt11char_traitsIwESaIwEEaSERKS2_" ||
                               sym == "__ZNSbIwSt11char_traitsIwESaIwEEaSEPKw" || sym == "__ZNSbIwSt11char_traitsIwESaIwEEpLEw" ||
                               sym == "__ZNSbIwSt11char_traitsIwESaIwEEaSEw" ||
                               sym == "__ZNSbIwSt11char_traitsIwESaIwEEpLERKS2_" || sym == "__ZNSbIwSt11char_traitsIwESaIwEEpLEPKw" ||
                               sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEmmPKw" || sym == "__ZNSbIwSt11char_traitsIwESaIwEE6resizeEm" ||
                               sym == "__ZNSbIwSt11char_traitsIwESaIwEE6insertEmRKS2_mm";
        const bool w_swap = sym == "__ZNSbIwSt11char_traitsIwESaIwEE4swapERS2_";
        const bool w_erase_it = sym == "__ZNSbIwSt11char_traitsIwESaIwEE5eraseEN9__gnu_cxx17__normal_iteratorIPwS2_EE" || sym == "__ZNSbIwSt11char_traitsIwESaIwEE5eraseEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_";
        const bool w_insert_it = sym == "__ZNSbIwSt11char_traitsIwESaIwEE6insertEN9__gnu_cxx17__normal_iteratorIPwS2_EEw" || sym == "__ZNSbIwSt11char_traitsIwESaIwEE6insertEN9__gnu_cxx17__normal_iteratorIPwS2_EEmw";
        const bool w_replace_it = sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_mw" ||
                                  sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_S5_S5_" ||
                                  sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_S6_S6_" ||
                                  sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_NS4_IPKwS2_EES9_";
        if (w_ctor_c || w_ctor_copy || w_dtor || w_destroy || w_append_cn ||
            w_assign_cn || w_assign_s || w_mutate || w_leak || w_end ||
            w_find_cn || w_find_c || w_substr || w_cmp_c || w_cmp_s || w_dispose ||
            w_copy_chars || w_hider || w_ctor0 || w_reads || w_hands || w_changes ||
            w_swap || w_erase_it || w_insert_it || w_replace_it) {
            auto wread = [&](uint32_t self, uint32_t* len) -> uint32_t {
                const uint32_t data = self ? memory.read<uint32_t>(self) : 0;
                if (data < 12 || memory.regionEnd(data - 12) < data) return 0;
                const uint32_t n = memory.read<uint32_t>(data - 12);
                if (memory.regionEnd(data) < static_cast<uint64_t>(data) + 4ull * n)
                    return 0;
                *len = n;
                return data;
            };
            auto wtext = [&](uint32_t self) {
                std::vector<uint32_t> out;
                uint32_t len = 0;
                const uint32_t data = wread(self, &len);
                out.reserve(len);
                for (uint32_t i = 0; i < len; ++i)
                    out.push_back(memory.read<uint32_t>(data + i * 4));
                return out;
            };
            // A run of guest characters, either counted or up to a NUL. The
            // bound is the end of the region either way, because bridge code
            // runs with the guest fault handler disarmed and an unterminated
            // string is the guest's mistake rather than a reason to leave the
            // window.
            auto wchars = [&](uint32_t at, uint32_t n, bool counted) {
                std::vector<uint32_t> out;
                while (!counted || out.size() < n) {
                    if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 4) break;
                    const uint32_t c = memory.read<uint32_t>(at);
                    if (!counted && !c) break;
                    out.push_back(c);
                    at += 4;
                    if (out.size() >= (1u << 20)) break;
                }
                return out;
            };
            auto wwrite = [&](uint32_t self, const std::vector<uint32_t>& text) -> bool {
                const uint32_t len = static_cast<uint32_t>(text.size());
                const uint32_t data = self ? memory.read<uint32_t>(self) : 0;
                const uint32_t rep =
                    data >= 12 && memory.regionEnd(data - 12) >= data ? data - 12 : 0;
                uint32_t cap = rep ? memory.read<uint32_t>(rep + 4) : 0;
                const int32_t refs =
                    rep ? static_cast<int32_t>(memory.read<uint32_t>(rep + 8)) : 1;
                if (memory.regionEnd(data) <
                    static_cast<uint64_t>(data) + 4ull * (cap + 1))
                    cap = 0;
                // A refcount below zero is the leaked mark and means one owner,
                // as for the narrow string: reallocating for it would move the
                // characters out from under the pointer that was handed out.
                if (rep && refs <= 0 && len <= cap) {
                    memory.write<uint32_t>(rep, len);
                    for (uint32_t i = 0; i < len; ++i)
                        memory.write<uint32_t>(data + i * 4, text[i]);
                    memory.write<uint32_t>(data + len * 4, 0);
                    return true;
                }
                const uint32_t want = libstdcxxCapacity(len, cap, 4);
                const uint32_t grown = heap_.alloc(12 + (want + 1) * 4);
                if (!grown) {
                    if (err) *err = "out of guest heap growing a std::wstring";
                    return false;
                }
                memory.write<uint32_t>(grown, len);
                memory.write<uint32_t>(grown + 4, want);
                memory.write<uint32_t>(grown + 8, 0);
                for (uint32_t i = 0; i < len; ++i)
                    memory.write<uint32_t>(grown + 12 + i * 4, text[i]);
                memory.write<uint32_t>(grown + 12 + len * 4, 0);
                if (rep) {
                    if (refs > 0)
                        memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
                    else
                        heap_.free(rep);
                }
                memory.write<uint32_t>(self, grown + 12);
                return true;
            };
            // Ordering: the shorter length first, then which string is longer.
            auto wcompare = [](const std::vector<uint32_t>& x,
                               const std::vector<uint32_t>& y) -> int32_t {
                const size_t n = std::min(x.size(), y.size());
                for (size_t i = 0; i < n; ++i)
                    if (x[i] != y[i]) return x[i] < y[i] ? -1 : 1;
                return static_cast<int32_t>(x.size()) - static_cast<int32_t>(y.size());
            };
            constexpr uint32_t kNpos = 0xFFFFFFFFu;

            // substr brings the room for its answer in r0, so `this` has moved
            // along one register and everything else with it.
            if (w_substr) {
                const uint32_t out = a.next();
                const std::vector<uint32_t> text = wtext(a.next());
                const uint32_t pos = a.next(), n = a.next();
                const size_t at = std::min<size_t>(pos, text.size());
                const size_t take = sclamp(n, at, text.size());
                memory.write<uint32_t>(out, 0);
                if (!wwrite(out, std::vector<uint32_t>(text.begin() + at,
                                                       text.begin() + at + take)))
                    return false;
                ret32(cpu, out);
                return true;
            }
            // _Rep::_M_destroy, whose `this` is the header itself: the guest
            // subtracted the twelve bytes before the call, and has already
            // decided the block is dead. See the narrow one for why the
            // refcount must not be looked at again here.
            if (w_destroy) {
                heap_.free(a.next());
                return true;
            }
            // _M_dispose, whose `this` is the header: one owner fewer, and the
            // block gone when the count taken away was zero or the leaked
            // mark. Never the shared empty representation.
            const uint32_t empty_rep =
                objc.boundDataSymbol("__ZNSbIwSt11char_traitsIwESaIwEE4_Rep20_S_empty_rep_storageE");
            if (w_dispose) {
                const uint32_t rep = a.next();
                if (rep && rep != empty_rep && memory.regionEnd(rep) >= static_cast<uint64_t>(rep) + 12) {
                    const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
                    if (refs <= 0) heap_.free(rep);
                    else memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
                }
                return true;
            }
            if (w_copy_chars) {
                const uint32_t dst = a.next(), k1 = a.next(), k2 = a.next();
                const std::vector<uint32_t> run = wchars(k1, k2 > k1 ? (k2 - k1) / 4 : 0, true);
                if (!run.empty() && memory.regionEnd(dst) >= static_cast<uint64_t>(dst) + 4ull * run.size())
                    for (size_t i = 0; i < run.size(); ++i) memory.write<uint32_t>(dst + 4 * static_cast<uint32_t>(i), run[i]);
                return true;
            }
            const uint32_t self = a.next();
            if (w_hider) {
                memory.write<uint32_t>(self, a.next());
                return true;
            }
            // The default constructor: the shared empty representation when
            // the guest imports it -- its inlined destructor compares against
            // that very address -- and one of this side's otherwise.
            if (w_ctor0) {
                uint32_t data = empty_rep ? empty_rep + 12 : 0;
                if (!data) {
                    const uint32_t fresh = heap_.alloc(16);
                    if (!fresh) {
                        if (err) *err = "out of guest heap making an empty std::wstring";
                        return false;
                    }
                    for (uint32_t k = 0; k < 16; k += 4) memory.write<uint32_t>(fresh + k, 0);
                    data = fresh + 12;
                }
                memory.write<uint32_t>(self, data);
                ret32(cpu, self);
                return true;
            }
            // What only reads: the characters' address, an end, a count.
            if (w_reads) {
                uint32_t len = 0;
                const uint32_t data = wread(self, &len);
                if (sym == "__ZNKSbIwSt11char_traitsIwESaIwEE6lengthEv" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE4sizeEv") { ret32(cpu, len); return true; }
                if (sym == "__ZNKSbIwSt11char_traitsIwESaIwEE5emptyEv") { ret32(cpu, len == 0); return true; }
                if (sym == "__ZNKSbIwSt11char_traitsIwESaIwEE8max_sizeEv") { ret32(cpu, ((0xFFFFFFFFu - 12u) / 4u - 1u) / 4u); return true; }
                if (!data) { ret32(cpu, 0); return true; }
                uint32_t at = 0;
                // _M_iend() is end() as a const_iterator, which is the
                // pointer itself.
                if (sym == "__ZNKSbIwSt11char_traitsIwESaIwEE3endEv" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE7_M_iendEv") at = len;
                if (sym == "__ZNKSbIwSt11char_traitsIwESaIwEEixEm" || sym == "__ZNKSbIwSt11char_traitsIwESaIwEE2atEm") at = std::min(a.next(), len);
                ret32(cpu, data + 4 * at);
                return true;
            }
            // What hands out a pointer to be written through: unshared and
            // marked leaked first, as _M_leak does.
            auto wleak = [&](uint32_t s) {
                const uint32_t d = memory.read<uint32_t>(s);
                if (d >= 12 && memory.read<uint32_t>(d - 8)) memory.write<uint32_t>(d - 4, 0xFFFFFFFFu);
            };
            if (w_hands) {
                const std::vector<uint32_t> text = wtext(self);
                const uint32_t pos = sym == "__ZNSbIwSt11char_traitsIwESaIwEE5beginEv" ? 0u
                                                                          : std::min<uint32_t>(a.next(), static_cast<uint32_t>(text.size()));
                if (!wwrite(self, text)) return false;
                wleak(self);
                const uint32_t data = memory.read<uint32_t>(self);
                ret32(cpu, data ? data + 4 * pos : 0);
                return true;
            }
            if (w_swap) {
                const uint32_t other = a.next();
                for (uint32_t s : {self, other}) {
                    const uint32_t d = s ? memory.read<uint32_t>(s) : 0;
                    if (d >= 12 && static_cast<int32_t>(memory.read<uint32_t>(d - 4)) < 0)
                        memory.write<uint32_t>(d - 4, 0);
                }
                if (self && other) {
                    const uint32_t mine = memory.read<uint32_t>(self);
                    memory.write<uint32_t>(self, memory.read<uint32_t>(other));
                    memory.write<uint32_t>(other, mine);
                }
                return true;
            }
            // The iterator forms: positions are where the iterators point in
            // this string's own characters.
            auto wpos = [&](uint32_t it, size_t len, uint32_t* at) {
                const uint32_t d = memory.read<uint32_t>(self);
                if (!d || it < d || (it - d) % 4 || (it - d) / 4 > len) {
                    if (err) *err = "std::wstring was given an iterator that does not point into it";
                    return false;
                }
                *at = (it - d) / 4;
                return true;
            };
            if (w_erase_it || w_insert_it) {
                std::vector<uint32_t> text = wtext(self);
                uint32_t at = 0, to = 0;
                if (!wpos(a.next(), text.size(), &at)) return false;
                bool answers = true;
                if (sym == "__ZNSbIwSt11char_traitsIwESaIwEE5eraseEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_") {
                    if (!wpos(a.next(), text.size(), &to) || to < at) return false;
                    text.erase(text.begin() + at, text.begin() + to);
                } else if (w_erase_it) {
                    if (at < text.size()) text.erase(text.begin() + at);
                } else if (sym == "__ZNSbIwSt11char_traitsIwESaIwEE6insertEN9__gnu_cxx17__normal_iteratorIPwS2_EEmw") {
                    const uint32_t n = a.next();
                    text.insert(text.begin() + at, n, a.next());
                    answers = false;
                } else {
                    text.insert(text.begin() + at, a.next());
                }
                if (!wwrite(self, text)) return false;
                if (answers) wleak(self);
                const uint32_t data = memory.read<uint32_t>(self);
                ret32(cpu, answers ? (data ? data + 4 * at : 0) : self);
                return true;
            }
            if (w_replace_it) {
                std::vector<uint32_t> text = wtext(self);
                uint32_t i1 = 0, i2 = 0;
                if (!wpos(a.next(), text.size(), &i1) || !wpos(a.next(), text.size(), &i2) || i2 < i1)
                    return false;
                std::vector<uint32_t> add;
                if (sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEN9__gnu_cxx17__normal_iteratorIPwS2_EES6_mw") {
                    const uint32_t n = a.next();
                    add.assign(n, a.next());
                } else {
                    const uint32_t k1 = a.next(), k2 = a.next();
                    add = wchars(k1, k2 > k1 ? (k2 - k1) / 4 : 0, true);
                }
                text.erase(text.begin() + i1, text.begin() + i2);
                text.insert(text.begin() + i1, add.begin(), add.end());
                if (!wwrite(self, text)) return false;
                ret32(cpu, self);
                return true;
            }
            // What adds to the end, which the whole string is not read out and
            // written back for; see GuestCowString::append.
            const bool w_add_c = sym == "__ZNSbIwSt11char_traitsIwESaIwEEpLEw";
            const bool w_add_s = sym == "__ZNSbIwSt11char_traitsIwESaIwEEpLERKS2_";
            const bool w_add_c0 = sym == "__ZNSbIwSt11char_traitsIwESaIwEEpLEPKw";
            if (w_append_cn || w_add_c || w_add_s || w_add_c0) {
                const uint32_t from = a.next();
                const std::vector<uint32_t> add =
                    w_add_c ? std::vector<uint32_t>(1, from)
                    : w_add_s ? wtext(from)
                              : wchars(from, w_append_cn ? a.next() : 0, w_append_cn);
                if (!GuestCowString<uint32_t>(memory, heap_)
                         .append(self, add.data(), static_cast<uint32_t>(add.size()))) {
                    if (err) *err = "out of guest heap growing a std::wstring";
                    return false;
                }
                ret32(cpu, self);
                return true;
            }
            if (w_changes) {
                std::vector<uint32_t> text = wtext(self);
                if (sym == "__ZNSbIwSt11char_traitsIwESaIwEE5clearEv") {
                    text.clear();
                } else if (sym == "__ZNSbIwSt11char_traitsIwESaIwEEaSERKS2_") {
                    text = wtext(a.next());
                } else if (sym == "__ZNSbIwSt11char_traitsIwESaIwEEaSEPKw") {
                    text = wchars(a.next(), 0, false);
                } else if (sym == "__ZNSbIwSt11char_traitsIwESaIwEEaSEw") {
                    // operator=(wchar_t): the string becomes that one character.
                    text.assign(1, a.next());
                } else if (sym == "__ZNSbIwSt11char_traitsIwESaIwEE7replaceEmmPKw") {
                    const uint32_t pos = a.next(), n = a.next();
                    const std::vector<uint32_t> add = wchars(a.next(), 0, false);
                    const size_t at = std::min<size_t>(pos, text.size());
                    const size_t gone = sclamp(n, at, text.size());
                    text.erase(text.begin() + at, text.begin() + at + gone);
                    text.insert(text.begin() + at, add.begin(), add.end());
                } else if (sym == "__ZNSbIwSt11char_traitsIwESaIwEE6resizeEm") {
                    text.resize(a.next(), 0);
                } else {  // insert(pos, str, pos2, n)
                    const uint32_t pos = a.next();
                    const std::vector<uint32_t> from = wtext(a.next());
                    const uint32_t pos2 = a.next(), n = a.next();
                    const size_t start = std::min<size_t>(pos2, from.size());
                    const size_t take = sclamp(n, start, from.size());
                    text.insert(text.begin() + std::min<size_t>(pos, text.size()), from.begin() + start,
                                from.begin() + start + take);
                }
                if (!wwrite(self, text)) return false;
                ret32(cpu, self);
                return true;
            }
            if (w_dtor) {
                const uint32_t data = self ? memory.read<uint32_t>(self) : 0;
                if (data >= 12) {
                    const uint32_t rep = data - 12;
                    const int32_t refs =
                        static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
                    if (refs > 0)
                        memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
                    else
                        heap_.free(rep);
                }
                return true;
            }
            // The copy constructor shares rather than clones, for the reason
            // the narrow one does: the guest's own inlined copies raise and
            // lower the same word, and a count that was never raised reaches
            // zero one owner early. A source that has been handed out for
            // writing -- refcount negative -- is the one that has to be cloned.
            if (w_ctor_copy) {
                const uint32_t other = a.next();
                const uint32_t data = other ? memory.read<uint32_t>(other) : 0;
                if (data < 12 || memory.regionEnd(data - 12) < data) {
                    if (err) {
                        *err = "std::wstring copied from a representation that is "
                               "not mapped";
                    }
                    return false;
                }
                const int32_t refs =
                    static_cast<int32_t>(memory.read<uint32_t>(data - 4));
                if (refs >= 0) {
                    memory.write<uint32_t>(data - 4, static_cast<uint32_t>(refs + 1));
                    memory.write<uint32_t>(self, data);
                } else {
                    const std::vector<uint32_t> text = wtext(other);
                    memory.write<uint32_t>(self, 0);
                    if (!wwrite(self, text)) return false;
                }
                ret32(cpu, self);
                return true;
            }
            if (w_ctor_c) {
                const std::vector<uint32_t> text = wchars(a.next(), 0, false);
                memory.write<uint32_t>(self, 0);
                if (!wwrite(self, text)) return false;
                ret32(cpu, self);
                return true;
            }
            if (w_find_cn || w_find_c) {
                std::vector<uint32_t> needle;
                uint32_t pos = 0;
                if (w_find_c) {
                    needle.push_back(a.next());
                    pos = a.next();
                } else {
                    const uint32_t src = a.next();
                    pos = a.next();
                    needle = wchars(src, a.next(), true);
                }
                const std::vector<uint32_t> text = wtext(self);
                uint32_t at = kNpos;
                if (needle.size() <= text.size()) {
                    for (size_t i = pos; i + needle.size() <= text.size(); ++i) {
                        if (std::equal(needle.begin(), needle.end(), text.begin() + i)) {
                            at = static_cast<uint32_t>(i);
                            break;
                        }
                    }
                }
                ret32(cpu, at);
                return true;
            }
            if (w_cmp_c || w_cmp_s) {
                const uint32_t other = a.next();
                const std::vector<uint32_t> mine = wtext(self);
                const std::vector<uint32_t> theirs =
                    w_cmp_c ? wchars(other, 0, false) : wtext(other);
                ret32(cpu, static_cast<uint32_t>(wcompare(mine, theirs)));
                return true;
            }
            std::vector<uint32_t> text = wtext(self);
            // Handing the characters out to be written through, and marking
            // that a pointer into them is loose so that the next copy clones.
            // The shared empty representation is the one this may not be done
            // to, and no capacity is what identifies it.
            if (w_leak || w_end) {
                if (!wwrite(self, text)) return false;
                const uint32_t data = memory.read<uint32_t>(self);
                if (data >= 12 && memory.read<uint32_t>(data - 8))
                    memory.write<uint32_t>(data - 4, 0xFFFFFFFFu);
                ret32(cpu, w_end ? data + static_cast<uint32_t>(text.size()) * 4 : self);
                return true;
            }
            if (w_assign_cn) {
                const uint32_t src = a.next();
                text = wchars(src, a.next(), true);
            } else if (w_assign_s) {
                text = wtext(a.next());
            } else {
                // _M_mutate makes room the caller fills itself, so the gap
                // keeps whatever was there rather than being zeroed: the
                // caller overwrites it, and a shortened string would otherwise
                // carry the zeros into its new length.
                const uint32_t pos = a.next(), gone = a.next(), added = a.next();
                const size_t at = std::min<size_t>(pos, text.size());
                const size_t drop = sclamp(gone, at, text.size());
                text.erase(text.begin() + at, text.begin() + at + drop);
                text.insert(text.begin() + at, added, 0);
            }
            if (!wwrite(self, text)) return false;
            ret32(cpu, self);
            return true;
        }
    }
    // The wide-character string functions.
    //
    // wchar_t is four bytes on both sides, so these are the byte versions with
    // a stride, and they are done here rather than by calling the host's
    // because the characters live in the guest window and the host's take a
    // pointer they would have to be handed the whole of.
    //
    // Bridged as a family. A guest that imports exactly one of them --
    // wcslen, say -- is no guide to which one the next guest will want.
    {
        const bool w_len = sym == "_wcslen";
        const bool w_cmp = sym == "_wcscmp";
        const bool w_ncmp = sym == "_wcsncmp";
        const bool w_cpy = sym == "_wcscpy";
        const bool w_ncpy = sym == "_wcsncpy";
        const bool w_chr = sym == "_wcschr";
        const bool w_rchr = sym == "_wcsrchr";
        const bool w_cat = sym == "_wcscat";
        const bool w_casecmp = sym == "_wcscasecmp" || sym == "_wcsncasecmp";
        if (w_len || w_cmp || w_ncmp || w_cpy || w_ncpy || w_chr || w_rchr ||
            w_cat || w_casecmp) {
            // Every one of these walks a guest string; the walk is bounded so
            // that an unterminated one stops at the end of the window rather
            // than running off it.
            auto wlen = [&](uint32_t at) -> uint32_t {
                uint32_t n = 0;
                while (at + 4 <= GuestMemory::kAddressSpace && memory.isMapped(at) &&
                       memory.read<uint32_t>(at)) {
                    ++n;
                    at += 4;
                }
                return n;
            };
            if (w_len) {
                ret32(cpu, wlen(a.next()));
                return true;
            }
            uint32_t dst = a.next();
            uint32_t src = a.next();
            const bool counted = w_ncmp || w_ncpy || sym == "_wcsncasecmp";
            uint32_t n = counted ? a.next() : 0;
            if (w_cmp || w_ncmp || w_casecmp) {
                for (uint32_t i = 0; !counted || i < n; ++i) {
                    uint32_t x = memory.read<uint32_t>(dst + i * 4);
                    uint32_t y = memory.read<uint32_t>(src + i * 4);
                    // The case-insensitive pair fold each character before
                    // comparing, and fold it as a wide character rather than
                    // as a byte: towlower knows about the ranges above 127
                    // that tolower does not, and those are the only ones a
                    // guest reaches for wcscasecmp about in the first place.
                    if (w_casecmp) {
                        x = static_cast<uint32_t>(towlower(static_cast<wint_t>(x)));
                        y = static_cast<uint32_t>(towlower(static_cast<wint_t>(y)));
                    }
                    if (x != y) { ret32(cpu, x < y ? -1 : 1); return true; }
                    if (!x) break;
                }
                ret32(cpu, 0);
                return true;
            }
            if (w_chr || w_rchr) {
                // The needle is the second argument and is a character, not a
                // string; the null terminator is findable, which is what makes
                // strrchr(s, 0) the end of the string.
                const uint32_t want = src;
                uint32_t found = 0;
                const uint32_t len = wlen(dst);
                for (uint32_t i = 0; i <= len; ++i) {
                    if (memory.read<uint32_t>(dst + i * 4) != want) continue;
                    found = dst + i * 4;
                    if (w_chr) break;
                }
                ret32(cpu, found);
                return true;
            }
            uint32_t out = dst;
            if (w_cat) out = dst + wlen(dst) * 4;
            uint32_t i = 0;
            for (;; ++i) {
                if (w_ncpy && i >= n) break;
                const uint32_t c = memory.read<uint32_t>(src + i * 4);
                memory.write<uint32_t>(out + i * 4, c);
                if (!c) break;
            }
            // strncpy pads the rest with zeroes; the others stopped on one.
            if (w_ncpy) {
                for (; i < n; ++i) memory.write<uint32_t>(out + i * 4, 0);
            }
            ret32(cpu, dst);
            return true;
        }
    }
    // Wide characters turned back into bytes, which unlike the family above is
    // not a walk with a stride: what a wchar_t becomes depends on the locale,
    // and only a real libc knows. So the guest's characters are copied out to
    // the host's own wcstombs and the bytes copied back.
    //
    // Which locale is the one setlocale answers with -- "C", because that is
    // the only one there is here -- so a character the C locale cannot spell
    // stops the conversion and the call answers (size_t)-1, exactly as the
    // guest's own library would have.
    if (sym == "_wcstombs") {
        uint32_t dst = a.next(), src = a.next(), n = a.next();
        std::vector<wchar_t> wide;
        for (uint32_t at = src;
             memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4; at += 4) {
            const uint32_t c = memory.read<uint32_t>(at);
            wide.push_back(static_cast<wchar_t>(c));
            if (!c) break;
            // A string with no terminator inside the guest window is one the
            // guest got wrong, and following it further is this side getting
            // it wrong too.
            if (wide.size() >= (1u << 20)) { ret32(cpu, UINT32_MAX); return true; }
        }
        if (wide.empty() || wide.back() != 0) wide.push_back(0);
        // A null destination is the first half of the two-pass call: it asks
        // how many bytes the conversion needs and writes nothing.
        if (!dst) {
            size_t need = ::wcstombs(nullptr, wide.data(), 0);
            ret32(cpu, static_cast<uint32_t>(need));
            return true;
        }
        const size_t cap = std::min<size_t>(n, room(dst));
        std::vector<char> out(cap + 1, 0);
        size_t got = ::wcstombs(out.data(), wide.data(), cap);
        if (got == static_cast<size_t>(-1)) { ret32(cpu, UINT32_MAX); return true; }
        // The terminator is written only when it fitted, which is the whole of
        // what "at most n bytes" means here.
        memory.writeBytes(dst, out.data(), got < cap ? got + 1 : got);
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    // The default constructor: an empty string.
    //
    // libstdc++ inlines this at every call site it can, so a binary can use
    // std::string heavily and never import it -- until one translation unit
    // is built without inlining and does.
    // The allocator overload is the same constructor: std::allocator<char> is
    // an empty class, so the reference the caller passes says nothing this
    // side reads. Some apps import this one and not the bare form -- g++ 4.2
    // emits whichever the call site spelled.
    if (sym == "__ZNSsC1Ev" || sym == "__ZNSsC2Ev" ||
        sym == "__ZNSsC1ERKSaIcE" || sym == "__ZNSsC2ERKSaIcE") {
        uint32_t self = a.next();
        memory.write<uint32_t>(self, 0);
        if (!swrite(self, std::string())) return false;
        ret32(cpu, self);
        return true;
    }
    // begin() and end(), which are plain char* in this implementation.
    //
    // end() has to leak the representation the same way at() does: the
    // characters have to belong to this string before their address is handed
    // out, or a write through the iterator lands in a buffer another copy is
    // still sharing.
    if (sym == "__ZNSs5beginEv" || sym == "__ZNSs3endEv" ||
        sym == "__ZNKSs5beginEv" || sym == "__ZNKSs3endEv") {
        uint32_t self = a.next();
        const bool mutable_ = sym[4] != 'K';
        std::string text = stext(self);
        if (mutable_ && !swrite(self, text)) return false;
        uint32_t data = memory.read<uint32_t>(self);
        const bool at_end = sym.find("3end") != std::string_view::npos;
        ret32(cpu, data ? data + (at_end ? static_cast<uint32_t>(text.size()) : 0) : 0);
        return true;
    }
    // The three the library throws from. There is nothing to throw to here --
    // the guest's frames are compiled with no handlers this side can unwind --
    // so the run stops where the throw was, which is where the guest would
    // have stopped anyway, and says which one it was.
    if (sym == "__ZSt17__throw_bad_allocv" ||
        sym == "__ZSt20__throw_length_errorPKc" ||
        sym == "__ZSt20__throw_out_of_rangePKc" ||
        sym == "__ZSt19__throw_logic_errorPKc" ||
        sym == "__ZSt21__throw_runtime_errorPKc" ||
        sym == "__ZSt24__throw_invalid_argumentPKc") {
        std::string what;
        if (sym != "__ZSt17__throw_bad_allocv") {
            uint32_t text = a.next();
            if (text && memory.isMapped(text)) {
                what = reinterpret_cast<const char*>(memory.host(text));
            }
        }
        NSLog(@"ios32: the guest threw %s%s%s", sym.c_str() + 5,
              what.empty() ? "" : ": ", what.c_str());
        return false;
    }
    // libc++'s, which carries an errno beside the message. Stopped for the
    // same reason and reported with the number spelled out, because a
    // system_error's whole content is that number and the guest is about to
    // lose it.
    if (sym == "__ZNSt3__120__throw_system_errorEiPKc") {
        const uint32_t ev = a.next();
        const std::string what = gstr(a.next());
        NSLog(@"ios32: the guest threw std::__1::system_error(%u, \"%s\"): %s",
              ev, what.c_str(), strerror(static_cast<int>(ev)));
        return false;
    }
    if (sym == "__ZNSsD1Ev" || sym == "__ZNSsD2Ev") {
        uint32_t self = a.next();
        uint32_t data = self ? memory.read<uint32_t>(self) : 0;
        if (data >= 12) {
            uint32_t rep = data - 12;
            int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
            // Shared with a copy that is still alive: hand it over rather than
            // pulling the characters out from under it.
            if (refs > 0) memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
            else heap_.free(rep);
        }
        return true;
    }
    // The other half of the destructor above, and the one an app reaches when
    // the compiler inlined the first half.
    //
    // _Rep::_M_dispose is a header function, so it is compiled into the guest:
    // it is the code that decrements the refcount, and it calls out to this
    // only once it has decided the representation has no owners left. So the
    // count has already been dealt with by the time this is entered -- reading
    // it again and sparing a rep that says it is shared would keep alive
    // exactly the block libstdc++ has just concluded is dead.
    //
    // `this` is the representation itself and not the string: the guest side
    // subtracted the twelve-byte header before the call, so there is no data
    // pointer here to walk back from.
    //
    // Two things this must not do. It must not test for the shared empty rep
    // -- _M_dispose is where that test lives (`this != &_S_empty_rep()`), and
    // repeating it here would be second-guessing the only caller there is. And
    // it must not read the allocator: libstdc++ passes one by reference, but
    // std::allocator<char> is empty, and the size it deallocates comes from
    // the rep's own capacity rather than from the argument. The guest heap
    // knows how big each of its blocks is, so neither is needed.
    if (sym == "__ZNSs4_Rep10_M_destroyERKSaIcE") {
        uint32_t rep = a.next();
        heap_.free(rep);
        return true;
    }
    // ---- libstdc++ iostreams
    //
    // The family used to be refused whole, and the reason given was that a
    // vtable written from the class declarations would put different functions
    // at the offsets a guest dispatches through, with nothing saying so. That
    // reason still holds; what has changed is that the tables no longer come
    // from the declarations. Every offset and every slot below was read out of
    // a staged binary -- see the table builder above LibcBridge::call for
    // where each one was read, and check_libstdcxx_vtable()
    // in tests/run_tests.py for the same facts counted back out.
    //
    // The shape of the answer. The guest's object is laid out exactly as
    // libstdc++ laid it out, and carries real vtables whose every slot is a
    // trap into here -- but all six of basic_streambuf's buffer pointers are
    // left zero, and the characters live on this side in a std::string. That
    // is what makes it tractable. <streambuf>'s inline half is written as
    // "use the buffer if there is one, otherwise call the virtual":
    // sputc tests pptr() < epptr() and falls to overflow(), sbumpc and sgetc
    // test gptr() < egptr() and fall to uflow() and underflow(). With the six
    // pointers zero every one of those tests fails, so every operation the
    // guest inlines funnels into a virtual this side owns, and there is no
    // guest buffer to keep in step with anything.
    //
    // Two worlds meet here and they are told apart by one lookup. A stream
    // *this* side constructed has a record in cxx_bufs_, and its characters
    // are the std::string in that record. A streambuf the *guest* defined --
    // three of the staged apps each carry their own basic_stringbuf over
    // their own allocator -- has no record, its buffer pointers are real guest
    // memory it set with setg/setp, and its overflow and underflow are its own
    // compiled code. For those, the base-class virtuals below do what
    // libstdc++'s do: fill the buffer while there is room and call the
    // derived class's virtual through the guest's own vtable when there is
    // not.
    //
    // What is still refused, by name, and why:
    //
    //   * libc++ (__ZNSt3__1...). A guest that links it links a different
    //     library with a different layout; nothing here is about it.
    //   * The wide-char streams a guest can name -- basic_istream<wchar_t> and
    //     friends. char_traits<wchar_t> is a second instantiation of all of
    //     this and no app has one to read the tables out of.
    //   * cout, cerr and cin. There is no console to be a stream of, and an
    //     app that writes to one is writing where nobody looks.
    //   * The locale facets. basic_ios::init caches ctype, num_put and num_get
    //     out of a locale and the guest's inlined widen() reaches them through
    //     __check_facet; a locale here would have to be a table of objects
    //     with vtables of their own, which is the invention this side refuses.
    //     init() leaves those three cached pointers null, and __check_facet's
    //     answer to a null facet is a call to __throw_bad_cast, which nothing
    //     here answers -- so a guest that inlined one stops with that name, at
    //     the call. None of the staged apps does: __ZSt18__throw_bad_castv is
    //     in no import table in the corpus, and a guest that widens at
    //     all calls basic_ios::widen out of line, which is
    //     answered below with the C locale's identity.
    //   * basic_filebuf. Its size is a Darwin ABI number (three 128-byte
    //     mbstate_t and a 44-byte pthread_mutex_t inside it), and the file
    //     streams above are shadowed by a host FILE* instead. Its VTT --
    //     a guest can bind __ZTTSt14basic_ifstream... -- goes with it:
    //     there is no laid-out ifstream for its entries to be address points
    //     into, and the one use of it seen hands it to a destructor
    //     that ignores it. The poisoned table an unprovided vtable already
    //     gets is a better answer than a table of stubs pointing at nothing.
    //
    // Where the pieces sit is above LibcBridge::call, beside the tables, so
    // that the file streams -- which are shadowed by a host FILE* rather than
    // laid out -- can use the same openmode bits and the same state word.

    // Every name in the family is a mangled one, so the whole block is behind
    // a test of that. Not a claim on the prefix -- the chain inside names what
    // it answers one symbol at a time and falls out of the bottom -- but the
    // several dozen comparisons below are then paid for only by C++ symbols.
    const bool cxx_mangled = sym.compare(0, 3, "__Z") == 0;
    // IOS32_STREAMWATCH=part-of-a-path: the C++ calls a guest makes after it
    // opens a file whose path has that in it, in order and by name. What a
    // guest reads a file through is not always one of the calls the reads
    // below are logged in, and a texture can go from filebuf::open to "not a
    // DDS file" through none of them.
    if (cxx_mangled && stream_watch_left_ > 0) {
        --stream_watch_left_;
        const std::string name = sym.str();
        CpuState& c = interpreter.cpu();
        NSLog(@"ios32: stream watch: %s (%#x, %#x, %#x) from %#x", name.c_str(), c.r[0], c.r[1],
              c.r[2], c.lr() & ~1u);
    }
    if (cxx_mangled) {
    // libc++'s half of the family, first, so that a std::__1 name does not
    // walk the libstdc++ arms below on its way to being answered. The two
    // sets of names cannot collide -- one is `St3__1` and the other is not --
    // and this claims nothing it does not name: see libcxxStreams, which
    // falls out of its own bottom for anything it has no answer for.
    {
        bool libcxx_ok = true;
        if (libcxxStreams(sym.str(), interpreter, objc, err, &libcxx_ok))
            return libcxx_ok;
    }
    // And libstdc++'s wide streams, which are a model of their own rather than
    // the narrow one widened; see wideIostream.
    {
        bool wide_ok = true;
        if (wideIostream(sym.str(), interpreter, objc, err, &wide_ok)) return wide_ok;
    }
    // The virtual-base offset, read the way the guest's own code reads it:
    // load the vptr and take the word three in front of it. A guest's own
    // ostringstream constructor and an inlined destructor both do exactly
    // this.
    auto vbaseOf = [&](uint32_t self) -> int32_t {
        if (!self || memory.regionEnd(self) < static_cast<uint64_t>(self) + 4) return 0;
        const uint32_t vptr = memory.read<uint32_t>(self);
        if (vptr < 12 || memory.regionEnd(vptr - 12) < static_cast<uint64_t>(vptr)) return 0;
        return static_cast<int32_t>(memory.read<uint32_t>(vptr - 12));
    };
    // The basic_ios behind an ostream or istream `this`.
    auto iosOf = [&](uint32_t self) -> uint32_t {
        return self ? self + static_cast<uint32_t>(vbaseOf(self)) : 0;
    };
    // The streambuf a basic_ios was tied to. Kept on this side by init() as
    // well as written into the guest's own field, so that the link does not
    // depend on _M_streambuf's offset being right -- the map is the answer and
    // the field is the fallback, for an object some other path built.
    auto bufOfIos = [&](uint32_t ios) -> uint32_t {
        auto it = cxx_ios_buf_.find(ios);
        if (it != cxx_ios_buf_.end()) return it->second;
        if (!ios || memory.regionEnd(ios) < static_cast<uint64_t>(ios) + kIosSize) return 0;
        return memory.read<uint32_t>(ios + kIosStreambuf);
    };
    auto bufOfStream = [&](uint32_t self) { return bufOfIos(iosOf(self)); };
    // The record of a stringbuf this side built, after the guest has laid the
    // buffer out itself. str(const string&) is _M_string.assign(s), then
    // _M_stringbuf_init, then _M_sync, and <sstream> defines all of it: gcc
    // 4.0 inlines the lot, so that the only call that arrives is the assign,
    // on a string like any other. The record kept the old text, the next
    // insertion went on after it, and a guest whose preprocessor empties one
    // stringstream between two fills read the first fill again.
    //
    // What says so is eback: _M_sync points the get area at the string
    // whatever the mode, and this side leaves it null. The text is then what
    // the pointers say it is, to the further of pptr and egptr, for the guest
    // may have put characters of its own through an inlined sputc since; and
    // the buffer goes back to a put area with no room and no get area, where
    // every access comes to the record.
    auto takeInlinedSync = [&](uint32_t sb, CxxStreamBuf& st) {
        if (st.file || st.is_file || memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kBufSize ||
            !memory.read<uint32_t>(sb + kSbEback))
            return;
        auto word = [&](uint32_t at) { return memory.read<uint32_t>(sb + at); };
        const uint32_t mode = word(kBufMode), data = word(kBufString);
        const bool in = mode & kModeIn, out = mode & kModeOut;
        const uint32_t end = std::max(word(kSbEgptr), out ? word(kSbPptr) : 0u);
        // A buffer of its own, by setbuf(), or pointers that are no string's.
        if (word(out ? kSbPbase : kSbEback) != data || end < data || memory.regionEnd(data) < end)
            return;
        st.text.assign(reinterpret_cast<const char*>(memory.host(data)), end - data);
        st.mode = mode;
        st.gpos = in ? std::min<size_t>(word(kSbGptr) - data, st.text.size()) : 0;
        st.ppos = out ? std::min<size_t>(word(kSbPptr) - data, st.text.size()) : 0;
        for (uint32_t at : {kSbEback, kSbGptr, kSbEgptr}) memory.write<uint32_t>(sb + at, 0);
        if (out) {  // as putArea
            memory.write<uint32_t>(sb + kSbPptr, end);
            memory.write<uint32_t>(sb + kSbEpptr, end);
        }
    };
    auto bufState = [&](uint32_t sb) -> CxxStreamBuf* {
        auto it = cxx_bufs_.find(sb);
        if (it != cxx_bufs_.end()) {
            takeInlinedSync(sb, it->second);
            return &it->second;
        }
        // A file stream this side constructed keeps its state under the
        // stream's own address, and its filebuf -- what rdbuf() answers, and
        // what an istream's basic_ios points at -- is a subobject a few words
        // into it: eight bytes for an ifstream or ofstream, twelve or sixteen
        // for an fstream, by compiler. filebuf::open already looked there
        // (see streamFileOf); the reads did not, so a file opened into the
        // stream's state was then read through a basic_ios that found none.
        for (uint32_t back : {8u, 12u, 16u}) {
            if (back > sb) break;
            it = cxx_bufs_.find(sb - back);
            if (it != cxx_bufs_.end() && it->second.is_file) return &it->second;
        }
        return nullptr;
    };
    // Mapped is not enough to write to. See GuestMemory::isWritable: bridge
    // code runs with the guest's fault handler disarmed, so a write to a page
    // that is mapped read-only -- any guest __TEXT -- is a bus error that ends
    // the host rather than a fault the guest is told about.
    //
    // This is the one write a *wrong* stream pointer reaches, and a wrong
    // stream pointer is not exotic: cout, cerr and cin are refused by name (see
    // the block comment above), so a guest that writes to one hands this an
    // unbound data import, `iosOf` reads two words of whatever is there, and
    // the address it computes is arithmetic rather than an object. An
    // SDK that streams its XML complaints to std::cerr has taken the host down
    // with a SIGBUS in exactly this line.
    auto setState = [&](uint32_t ios, uint32_t bits) {
        if (!ios || memory.regionEnd(ios) < static_cast<uint64_t>(ios) + kIosSize) return;
        if (!memory.isWritable(ios + kIosState) ||
            !memory.isWritable(ios + kIosState + 3)) {
            return;
        }
        memory.write<uint32_t>(ios + kIosState, memory.read<uint32_t>(ios + kIosState) | bits);
    };
    auto sbWord = [&](uint32_t sb, uint32_t at) -> uint32_t {
        if (!sb || memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kSbSize) return 0;
        return memory.read<uint32_t>(sb + at);
    };
    auto sbSet = [&](uint32_t sb, uint32_t at, uint32_t v) {
        if (sb && memory.regionEnd(sb) >= static_cast<uint64_t>(sb) + kSbSize &&
            memory.isWritable(sb + at))
            memory.write<uint32_t>(sb + at, v);
    };

    // A stringbuf the guest constructed inline -- see _M_stringbuf_init
    // further down -- keeps its characters in its own _M_string, and its six
    // pointers point into them. These are <sstream.tcc>'s algorithms over that
    // layout: a string's length and capacity are the two words twelve and
    // eight bytes in front of its characters.
    auto gsbSize = [&](uint32_t data) -> uint32_t {
        return data >= 12 && memory.regionEnd(data - 12) >= data ? memory.read<uint32_t>(data - 12) : 0;
    };
    auto gsbCap = [&](uint32_t data) -> uint32_t {
        return data >= 12 && memory.regionEnd(data - 12) >= data ? memory.read<uint32_t>(data - 8) : 0;
    };
    auto gsbMode = [&](uint32_t sb) -> uint32_t {
        return memory.regionEnd(sb) >= static_cast<uint64_t>(sb) + kBufSize
                   ? memory.read<uint32_t>(sb + kBufMode)
                   : 0;
    };
    // _M_sync: the get area over the string's length, the put area over its
    // capacity, and the put pointer `o` in. A base that is not the string's own
    // characters is a setbuf() array, whose get area is `i` long.
    auto gsbSync = [&](uint32_t sb, uint32_t base, uint32_t i, uint32_t o) {
        if (memory.regionEnd(sb) < static_cast<uint64_t>(sb) + kBufSize) return;
        const uint32_t mode = gsbMode(sb);
        const uint32_t data = memory.read<uint32_t>(sb + kBufString);
        uint32_t endg = base + gsbSize(data);
        uint32_t endp = base + gsbCap(data);
        if (base != data) {
            endg += i;
            i = 0;
            endp = endg;
        }
        if (mode & kModeIn) {
            sbSet(sb, kSbEback, base);
            sbSet(sb, kSbGptr, base + i);
            sbSet(sb, kSbEgptr, endg);
        }
        if (mode & kModeOut) {
            sbSet(sb, kSbPbase, base);
            sbSet(sb, kSbPptr, base + o);
            sbSet(sb, kSbEpptr, endp);
            if (!(mode & kModeIn)) {
                sbSet(sb, kSbEback, endg);
                sbSet(sb, kSbGptr, endg);
                sbSet(sb, kSbEgptr, endg);
            }
        }
    };
    // egptr() follows what has been written, which is how a stringstream
    // reads back its own insertions.
    auto gsbUpdateEgptr = [&](uint32_t sb) {
        const uint32_t p = sbWord(sb, kSbPptr);
        if (p && p > sbWord(sb, kSbEgptr)) {
            if (gsbMode(sb) & kModeIn) {
                sbSet(sb, kSbEgptr, p);
            } else {
                sbSet(sb, kSbEback, p);
                sbSet(sb, kSbGptr, p);
                sbSet(sb, kSbEgptr, p);
            }
        }
    };
    // A string representation given up: the shared empty one is never freed,
    // and any other goes when its last owner does.
    auto releaseRep = [&](uint32_t data) {
        if (data < 12 || memory.regionEnd(data - 12) < data) return;
        const uint32_t rep = data - 12;
        if (memory.read<uint32_t>(rep + 4) == 0) return;
        const int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
        if (refs > 0) memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
        else heap_.free(rep);
    };
    // overflow: in place while there is room, and otherwise a string of twice
    // the capacity -- at least 512 -- with everything the put area held and
    // the new character, swapped in and synced.
    auto gsbOverflow = [&](uint32_t sb, uint32_t c, uint32_t* out) -> bool {
        *out = kEof;
        if (!(gsbMode(sb) & kModeOut)) return true;
        if (c == kEof) {
            *out = 0;
            return true;
        }
        const uint32_t data = memory.read<uint32_t>(sb + kBufString);
        const uint32_t pbase = sbWord(sb, kSbPbase), pptr = sbWord(sb, kSbPptr),
                       epptr = sbWord(sb, kSbEpptr);
        if (pptr && pptr < epptr) {
            if (!memory.isWritable(pptr)) return true;
            memory.write<uint8_t>(pptr, static_cast<uint8_t>(c & 0xFF));
        } else {
            const uint32_t len = std::max<uint32_t>(2 * gsbCap(data), 512);
            const uint32_t used = pbase ? epptr - pbase : 0;
            const uint32_t rep = heap_.alloc(12 + len + 1);
            if (!rep) {
                if (err) *err = "out of guest heap growing a std::stringbuf";
                return false;
            }
            memory.write<uint32_t>(rep, used + 1);
            memory.write<uint32_t>(rep + 4, len);
            memory.write<uint32_t>(rep + 8, 0);
            if (used && memory.regionEnd(pbase) >= static_cast<uint64_t>(pbase) + used)
                memmove(memory.host(rep + 12), memory.host(pbase), used);
            memory.write<uint8_t>(rep + 12 + used, static_cast<uint8_t>(c & 0xFF));
            memory.write<uint8_t>(rep + 12 + used + 1, 0);
            const uint32_t goff = sbWord(sb, kSbGptr) - sbWord(sb, kSbEback);
            const uint32_t poff = pptr - pbase;
            memory.write<uint32_t>(sb + kBufString, rep + 12);
            releaseRep(data);
            gsbSync(sb, rep + 12, goff, poff);
        }
        sbSet(sb, kSbPptr, sbWord(sb, kSbPptr) + 1);
        *out = c & 0xFF;
        return true;
    };
