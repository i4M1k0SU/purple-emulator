// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: ICU -- bidi, break iterators, normalisation (answered here), the character properties -- and a few of libm's classifiers.
    if (sym == "_uregex_appendReplacement" || sym == "_uregex_appendTail") {
        const bool replacing = sym == "_uregex_appendReplacement";
        IcuRegex* re = icuRegexFor(a.next());
        uint32_t rep = 0;
        int32_t rep_len = 0;
        if (replacing) {
            rep = a.next();
            rep_len = static_cast<int32_t>(a.next());
        }
        const uint32_t dest_pp = a.next(), cap_p = a.next(), status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        if (!dest_pp || !range(dest_pp, 4)) return bail(sym.c_str());
        if (!cap_p || !range(cap_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        const uint32_t dest_g = memory.read<uint32_t>(dest_pp);
        int32_t cap = static_cast<int32_t>(memory.read<uint32_t>(cap_p));
        std::vector<IcuChar> replacement;
        if (replacing && !icuText(rep, rep_len, &replacement))
            return bail(sym.c_str());
        IcuChar* dest = nullptr;
        if (dest_g && cap > 0) {
            dest = reinterpret_cast<IcuChar*>(
                range(dest_g, static_cast<uint64_t>(cap) * 2));
            if (!dest) return bail(sym.c_str());
        } else {
            cap = 0;  // a destination with no room is a destination of none
        }
        IcuChar* moved = dest;
        int32_t left = cap;
        int32_t need = 0;
        if (!re || !re->re) {
            if (!icuFailure(status)) status = kIcuIllegalArgument;
        } else if (replacing) {
            static auto rep_fn = (IcuReplaceFn)icuEntry("uregex_appendReplacement");
            if (rep_fn) {
                need = rep_fn(re->re, replacement.data(),
                              static_cast<int32_t>(replacement.size()) - 1,
                              &moved, &left, &status);
            } else if (!icuFailure(status)) {
                status = kIcuInternalError;
            }
        } else {
            static auto tail_fn = (IcuTailFn)icuEntry("uregex_appendTail");
            if (tail_fn) need = tail_fn(re->re, &moved, &left, &status);
            else if (!icuFailure(status)) status = kIcuInternalError;
        }
        memory.write<uint32_t>(
            dest_pp, dest ? dest_g + static_cast<uint32_t>((moved - dest) * 2)
                          : dest_g);
        memory.write<uint32_t>(cap_p, static_cast<uint32_t>(left));
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, static_cast<uint32_t>(need));
        return true;
    }
    }  // and on into case 316
    case 316: {
    if (sym == "_u_strlen") {
        // Counted here rather than forwarded, for the reason gstr gives above:
        // ICU's own u_strlen walks to a terminator with no bound, so one guest
        // pointer with none behind it takes the walk into unmapped memory and
        // the process with it. The answer is the same one ICU would give for
        // every string that has a terminator, and the region's length for the
        // one that does not -- which is the bound gstr settles for too.
        const uint32_t s = a.next();
        uint32_t n = 0;
        if (s) {
            const uint64_t space = room(s) / 2;
            while (n < space && memory.read<IcuChar>(s + n * 2)) ++n;
        }
        ret32(cpu, n);
        return true;
    }
    }  // and on into case 317
    case 317: {
    // ICU's character properties: a code point in, a number out, the same
    // on both sides. A UBool answer is a byte and is widened as one.
    if (sym == "_u_charDirection" || sym == "_u_charType" || sym == "_u_charDigitValue" ||
        sym == "_u_isdefined" || sym == "_u_tolower" || sym == "_u_toupper" ||
        sym == "_u_getIntPropertyValue" || sym == "_u_hasBinaryProperty") {
        const int32_t c = static_cast<int32_t>(a.next());
        if (sym == "_u_getIntPropertyValue" || sym == "_u_hasBinaryProperty") {
            const int32_t which = static_cast<int32_t>(a.next());
            if (sym == "_u_getIntPropertyValue") {
                static auto fn = (int32_t (*)(int32_t, int32_t))icuEntry("u_getIntPropertyValue");
                ret32(cpu, static_cast<uint32_t>(fn ? fn(c, which) : 0));
            } else {
                static auto fn = (int8_t (*)(int32_t, int32_t))icuEntry("u_hasBinaryProperty");
                ret32(cpu, fn && fn(c, which) ? 1u : 0u);
            }
            return true;
        }
        if (sym == "_u_isdefined") {
            static auto fn = (int8_t (*)(int32_t))icuEntry("u_isdefined");
            ret32(cpu, fn && fn(c) ? 1u : 0u);
            return true;
        }
        static auto direction = (int32_t (*)(int32_t))icuEntry("u_charDirection");
        static auto type = (int8_t (*)(int32_t))icuEntry("u_charType");
        static auto digit = (int32_t (*)(int32_t))icuEntry("u_charDigitValue");
        static auto lower = (int32_t (*)(int32_t))icuEntry("u_tolower");
        static auto upper = (int32_t (*)(int32_t))icuEntry("u_toupper");
        int32_t v = 0;
        if (sym == "_u_charDirection") v = direction ? direction(c) : 0;
        else if (sym == "_u_charType") v = type ? type(c) : 0;
        else if (sym == "_u_charDigitValue") v = digit ? digit(c) : -1;
        else if (sym == "_u_tolower") v = lower ? lower(c) : c;
        else v = upper ? upper(c) : c;
        ret32(cpu, static_cast<uint32_t>(v));
        return true;
    }
    // Break iterators: (type, locale, text, length, status), the text copied
    // and kept, since ICU works on it in place for as long as it is set.
    if (sym == "_ubrk_open" || sym == "_ubrk_setText") {
        static auto open_fn = (void* (*)(int32_t, const char*, const IcuChar*, int32_t, IcuStatus*))
            icuEntry("ubrk_open");
        static auto set_fn = (void (*)(void*, const IcuChar*, int32_t, IcuStatus*))icuEntry("ubrk_setText");
        const bool opening = sym == "_ubrk_open";
        const uint32_t first = a.next();
        const uint32_t locale_at = opening ? a.next() : 0;
        const uint32_t text = a.next();
        const int32_t len = static_cast<int32_t>(a.next());
        const uint32_t status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        IcuBreak* b = nullptr;
        if (opening) {
            b = new IcuBreak;
        } else {
            const uint32_t i = first - kIcuBreakBase;
            b = i < icu_breaks_.size() ? icu_breaks_[i] : nullptr;
        }
        std::vector<IcuChar> copy;
        if (!b || (text && !icuText(text, len, &copy))) {
            if (opening) delete b;
            if (!b) status = kIcuIllegalArgument;
            else return bail(sym.c_str());
        } else if (!icuFailure(status)) {
            if (text) b->text = std::move(copy);
            const IcuChar* t = text ? b->text.data() : nullptr;
            const int32_t n = text ? static_cast<int32_t>(b->text.size()) - 1 : 0;
            if (opening) {
                const std::string locale = locale_at ? gstr(locale_at) : std::string();
                b->bi = open_fn ? open_fn(static_cast<int32_t>(first), locale_at ? locale.c_str() : nullptr, t, n,
                                          &status)
                                : nullptr;
                if (!open_fn) status = kIcuInternalError;
            } else if (set_fn) {
                set_fn(b->bi, t, n, &status);
            }
        }
        uint32_t handle = 0;
        if (opening && b) {
            if (b->bi) {
                icu_breaks_.push_back(b);
                handle = kIcuBreakBase + static_cast<uint32_t>(icu_breaks_.size()) - 1;
            } else {
                delete b;
            }
        }
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        if (opening) ret32(cpu, handle);
        return true;
    }
    if (sym == "_ubrk_following" || sym == "_ubrk_preceding" || sym == "_ubrk_close") {
        const uint32_t i = a.next() - kIcuBreakBase;
        IcuBreak* b = i < icu_breaks_.size() ? icu_breaks_[i] : nullptr;
        if (sym == "_ubrk_close") {
            static auto close_fn = (void (*)(void*))icuEntry("ubrk_close");
            if (b) {
                if (close_fn && b->bi) close_fn(b->bi);
                delete b;
                icu_breaks_[i] = nullptr;
            }
            return true;
        }
        static auto following = (int32_t (*)(void*, int32_t))icuEntry("ubrk_following");
        static auto preceding = (int32_t (*)(void*, int32_t))icuEntry("ubrk_preceding");
        const int32_t offset = static_cast<int32_t>(a.next());
        auto fn = sym == "_ubrk_following" ? following : preceding;
        ret32(cpu, static_cast<uint32_t>(b && fn ? fn(b->bi, offset) : -1));  // UBRK_DONE
        return true;
    }
    // ---- the bidi algorithm: an object by handle and its paragraph copied
    // and kept, as a break iterator's text is.
    if (sym == "_ubidi_open" || sym == "_ubidi_close" || sym == "_ubidi_setPara" || sym == "_ubidi_countRuns" ||
        sym == "_ubidi_getLength" || sym == "_ubidi_getProcessedLength" || sym == "_ubidi_getResultLength" ||
        sym == "_ubidi_getVisualMap" || sym == "_ubidi_setInverse" || sym == "_ubidi_writeReordered") {
        if (sym == "_ubidi_open") {
            static auto fn = (void* (*)())icuEntry("ubidi_open");
            void* bidi = fn ? fn() : nullptr;
            if (!bidi) { ret32(cpu, 0); return true; }
            auto* rec = new IcuBreak;
            rec->bi = bidi;
            icu_bidis_.push_back(rec);
            ret32(cpu, kIcuBidiBase + static_cast<uint32_t>(icu_bidis_.size()) - 1);
            return true;
        }
        const uint32_t h = a.next();
        const uint32_t i = h - kIcuBidiBase;
        IcuBreak* rec = i < icu_bidis_.size() ? icu_bidis_[i] : nullptr;
        if (sym == "_ubidi_close") {
            static auto fn = (void (*)(void*))icuEntry("ubidi_close");
            if (rec) {
                if (fn && rec->bi) fn(rec->bi);
                delete rec;
                icu_bidis_[i] = nullptr;
            }
            return true;
        }
        if (sym == "_ubidi_setInverse") {
            static auto fn = (void (*)(void*, int8_t))icuEntry("ubidi_setInverse");
            const int8_t on = static_cast<int8_t>(a.next());
            if (rec && fn) fn(rec->bi, on);
            return true;
        }
        if (sym == "_ubidi_getLength" || sym == "_ubidi_getProcessedLength") {
            static auto len_fn = (int32_t (*)(const void*))icuEntry("ubidi_getLength");
            static auto proc_fn = (int32_t (*)(const void*))icuEntry("ubidi_getProcessedLength");
            auto fn = sym == "_ubidi_getLength" ? len_fn : proc_fn;
            ret32(cpu, static_cast<uint32_t>(rec && fn ? fn(rec->bi) : 0));
            return true;
        }
        // The rest end in a status, which ICU will not act past if it already
        // holds a failure.
        uint32_t args[5] = {};
        const int nargs = sym == "_ubidi_setPara" ? 5 : sym == "_ubidi_writeReordered" ? 4
                          : sym == "_ubidi_getVisualMap" ? 2 : 1;
        for (int k = 0; k < nargs; ++k) args[k] = a.next();
        const uint32_t status_p = args[nargs - 1];
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        uint32_t answer = 0;
        if (!rec) {
            if (!icuFailure(status)) status = kIcuIllegalArgument;
        } else if (sym == "_ubidi_setPara") {
            // (bidi, text, length, paraLevel, embeddingLevels, status): the
            // levels array would be ICU's to keep too, and is not passed on.
            static auto fn = (void (*)(void*, const IcuChar*, int32_t, uint8_t, uint8_t*, IcuStatus*))icuEntry("ubidi_setPara");
            std::vector<IcuChar> text;
            if (!icuText(args[0], static_cast<int32_t>(args[1]), &text)) return bail(sym.c_str());
            rec->text = std::move(text);
            if (fn) fn(rec->bi, rec->text.data(), static_cast<int32_t>(rec->text.size()) - 1,
                       static_cast<uint8_t>(args[2]), nullptr, &status);
        } else if (sym == "_ubidi_countRuns") {
            static auto fn = (int32_t (*)(void*, IcuStatus*))icuEntry("ubidi_countRuns");
            answer = static_cast<uint32_t>(fn ? fn(rec->bi, &status) : 0);
        } else if (sym == "_ubidi_getResultLength") {
            static auto fn = (int32_t (*)(const void*, IcuStatus*))icuEntry("ubidi_getResultLength");
            answer = static_cast<uint32_t>(fn ? fn(rec->bi, &status) : 0);
        } else if (sym == "_ubidi_getVisualMap") {
            static auto len_fn = (int32_t (*)(const void*, IcuStatus*))icuEntry("ubidi_getResultLength");
            static auto fn = (void (*)(void*, int32_t*, IcuStatus*))icuEntry("ubidi_getVisualMap");
            IcuStatus probe = kIcuZeroError;
            const int32_t n = len_fn ? len_fn(rec->bi, &probe) : 0;
            if (n > 0 && (!range(args[0], 4ull * n) || !fn)) status = kIcuIllegalArgument;
            else if (n > 0) fn(rec->bi, reinterpret_cast<int32_t*>(memory.host(args[0])), &status);
        } else {
            // (bidi, dest, destSize, options, status), into the guest's buffer.
            static auto fn = (int32_t (*)(void*, IcuChar*, int32_t, uint16_t, IcuStatus*))icuEntry("ubidi_writeReordered");
            const int32_t room = static_cast<int32_t>(args[1]);
            if (room < 0 || (room && !range(args[0], 2ull * room)) || !fn) status = kIcuIllegalArgument;
            else answer = static_cast<uint32_t>(fn(rec->bi, room ? reinterpret_cast<IcuChar*>(memory.host(args[0])) : nullptr,
                                                   room, static_cast<uint16_t>(args[2]), &status));
        }
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, answer);
        return true;
    }
    if (sym == "_ublock_getCode") {
        static auto fn = (int32_t (*)(int32_t))icuEntry("ublock_getCode");
        const int32_t c = static_cast<int32_t>(a.next());
        ret32(cpu, static_cast<uint32_t>(fn ? fn(c) : 0));
        return true;
    }
    // Normalisation to NFC, answered by this side with what the SDK publishes
    // (icunfc, beside icuEntry): the instance is a token of its own, and the
    // strings are the guest's, read as they were handed to ICU -- a copy, at
    // the length found -- and written where they lie, as ICU writes them:
    // the length always, the units and a terminator where they fit, and
    // U_STRING_NOT_TERMINATED_WARNING or U_BUFFER_OVERFLOW_ERROR where they
    // do not. The result is made apart and copied in, so nothing is written
    // past its terminator, where ICU, which works in the destination itself
    // where the string fits in it, may leave what it made on the way -- a
    // character's decomposition, composed back -- and past an overflow
    // nothing is written at all, where ICU may have left the part of its
    // result it had made before it ran out of room. Neither is any part of
    // ICU's answer.
    if (sym == "_unorm2_getNFCInstance") {
        const uint32_t status_p = a.next();
        IcuStatus status = range(status_p, 4) ? static_cast<IcuStatus>(memory.read<uint32_t>(status_p)) : kIcuIllegalArgument;
        const void* n = icunfc::properties() && !icuFailure(status) ? icunfc::instance() : nullptr;
        if (range(status_p, 4)) memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, n ? objc.opaqueHandle(n) : 0);
        return true;
    }
    if (sym == "_unorm2_hasBoundaryBefore") {
        const icunfc::Properties* props = icunfc::properties();
        const bool nfc = objc.opaqueFor(a.next()) == icunfc::instance();
        const int32_t c = static_cast<int32_t>(a.next());
        ret32(cpu, nfc && props && icunfc::boundaryBefore(*props, c) ? 1u : 0u);
        return true;
    }
    if (sym == "_unorm2_normalize" || sym == "_unorm2_spanQuickCheckYes") {
        const bool span = sym == "_unorm2_spanQuickCheckYes";
        const bool nfc = objc.opaqueFor(a.next()) == icunfc::instance();
        const uint32_t src = a.next();
        int32_t len = static_cast<int32_t>(a.next());
        const uint32_t dest = span ? 0 : a.next();
        const int32_t room = span ? 0 : static_cast<int32_t>(a.next());
        const uint32_t status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        std::vector<IcuChar> text;
        if (!icuText(src, len, &text)) return bail(sym.c_str());
        len = static_cast<int32_t>(text.size()) - 1;
        const icunfc::Properties* props = icunfc::properties();
        uint32_t answer = 0;
        if (icuFailure(status)) {
            // ICU acts on nothing past a failure it is handed.
        } else if (!nfc) {
            status = kIcuIllegalArgument;
        } else if (span) {
            if (props) answer = static_cast<uint32_t>(icunfc::spanQuickCheckYes(*props, text.data(), len));
            else status = kIcuInternalError;
        } else if (room < 0 || (room && !range(dest, 2ull * room))) {
            status = kIcuIllegalArgument;
        } else {
            std::vector<IcuChar> made;
            if (!icunfc::normalize(text.data(), len, &made)) {
                status = kIcuInternalError;
            } else {
                const int32_t made_len = static_cast<int32_t>(made.size());
                answer = static_cast<uint32_t>(made_len);
                // u_terminateUChars, after the copy UnicodeString::extract makes.
                if (made_len <= room) memcpy(memory.host(dest), made.data(), made.size() * 2);
                if (made_len < room) {
                    memory.write<uint16_t>(dest + 2u * static_cast<uint32_t>(made_len), 0);
                    if (status == kIcuStringNotTerminated) status = kIcuZeroError;
                } else if (made_len == room) {
                    status = kIcuStringNotTerminated;
                } else {
                    status = kIcuBufferOverflow;
                }
            }
        }
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, answer);
        return true;
    }
    // A second expression of the same pattern, with no text set: its own
    // copy of the pattern, as uregex_open's is.
    if (sym == "_uregex_clone") {
        static auto clone_fn = (void* (*)(const void*, IcuStatus*))icuEntry("uregex_clone");
        IcuRegex* from = icuRegexFor(a.next());
        const uint32_t status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        uint32_t handle = 0;
        if (!from || !from->re) {
            if (!icuFailure(status)) status = kIcuIllegalArgument;
        } else if (!icuFailure(status)) {
            auto* re = new IcuRegex;
            re->pattern = from->pattern;
            re->re = clone_fn ? clone_fn(from->re, &status) : nullptr;
            if (!clone_fn) status = kIcuInternalError;
            if (re->re) {
                icuRegexes().push_back(re);
                handle = kIcuRegexBase + static_cast<uint32_t>(icuRegexes().size()) - 1;
            } else {
                delete re;
            }
        }
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, handle);
        return true;
    }
    // Case mapping of a whole string by a locale's rules: (dest, capacity,
    // src, length, locale, status). The units are the guest's own, measured
    // here first; ICU writes no further than the capacity it is told.
    if (sym == "_u_strToLower" || sym == "_u_strToUpper") {
        static auto to_lower = (int32_t (*)(IcuChar*, int32_t, const IcuChar*, int32_t, const char*, IcuStatus*))
            icuEntry("u_strToLower");
        static auto to_upper = (int32_t (*)(IcuChar*, int32_t, const IcuChar*, int32_t, const char*, IcuStatus*))
            icuEntry("u_strToUpper");
        const uint32_t dest = a.next();
        const int32_t capacity = static_cast<int32_t>(a.next());
        const uint32_t src = a.next();
        int32_t length = static_cast<int32_t>(a.next());
        const uint32_t locale_at = a.next(), status_at = a.next();
        IcuStatus status = range(status_at, 4) ? memory.read<int32_t>(status_at) : kIcuIllegalArgument;
        auto fn = sym == "_u_strToLower" ? to_lower : to_upper;
        if (length < 0 && src) {
            length = 0;
            const uint64_t space = room(src) / 2;
            while (static_cast<uint64_t>(length) < space && memory.read<IcuChar>(src + 2 * length)) ++length;
        }
        const std::string locale = locale_at ? gstr(locale_at) : std::string();
        int32_t n = 0;
        if (!fn) {
            status = kIcuInternalError;
        } else if (!icuFailure(status)) {
            if (capacity < 0 || (capacity && !range(dest, 2ull * capacity)) || (length && !range(src, 2ull * length)))
                status = kIcuIllegalArgument;
            else
                n = fn(capacity ? reinterpret_cast<IcuChar*>(memory.host(dest)) : nullptr, capacity,
                       length ? reinterpret_cast<const IcuChar*>(memory.host(src)) : nullptr, length,
                       locale_at ? locale.c_str() : nullptr, &status);
        }
        if (range(status_at, 4)) memory.write<int32_t>(status_at, status);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    if (sym == "_u_errorName") {
        static auto name_fn = (IcuErrorNameFn)icuEntry("u_errorName");
        const IcuStatus code = static_cast<IcuStatus>(a.next());
        const char* text = name_fn ? name_fn(code) : nullptr;
        // Only reachable on a host with no ICU, which is the one case where
        // every shim above has already put this very code in the status --
        // so it is the name of what actually happened, not a stand-in for
        // whatever the guest asked about.
        if (!text) text = "U_INTERNAL_PROGRAM_ERROR";
        // ICU's answer is a static string of its own, so the guest is entitled
        // to keep the pointer -- and cannot be handed this one. A copy per
        // distinct name for the session, as the exception strings above are
        // kept: the names are a fixed set, and a fresh allocation per call
        // would leak one every time a guest logged the same failure.
        uint32_t at = 0;
        auto it = icu_error_names_.find(text);
        if (it != icu_error_names_.end()) {
            at = it->second;
        } else {
            const size_t n = strlen(text);
            at = heap_.alloc(static_cast<uint32_t>(n) + 1);
            // Remembered only when there was something to remember, so that a
            // heap that had no room this once is asked again rather than
            // answering null for this name for the rest of the session.
            if (at) {
                memory.writeBytes(at, text, n);
                memory.write<uint8_t>(at + static_cast<uint32_t>(n), 0);
                icu_error_names_.emplace(text, at);
            }
        }
        ret32(cpu, at);
        return true;
    }
    }  // and on into case 318

    // ---- what the compatibility survey found nothing answering
    //
    // tools/compat/static_survey.py ranked every import of 191 apps that
    // nothing here answered by how many apps it stops, and these are the
    // small ones from the top of that list, in no order but this file's.
    case 318: {
    // ---- the rest of libc the 191-app survey found
    //
    // A string a function hands out as its own lives in a cell of this
    // side's, one per distinct text.
    auto textCell = [&](const std::string& key, const std::string& text) -> uint32_t {
        uint32_t& at = libc_text_cells_[key];
        if (!at && (at = heap_.alloc(static_cast<uint32_t>(text.size()) + 1)))
            memcpy(memory.host(at), text.c_str(), text.size() + 1);
        return at;
    };
    // ptrace, which an app of this era calls once, with PT_DENY_ATTACH, to
    // keep a debugger off it -- and usually through dlsym, so that the name
    // is not in its import table. One spells "ptrace" out of a scrambled array,
    // asks dlsym(dlopen(NULL)) for it and calls the answer unchecked, and a
    // null there is the end of its launch. There is no debugger to deny here,
    // so the call succeeds; and having an answer is what lets dlsym hand back a
    // trap rather than a null.
    if (sym == "_ptrace") {
        ret32(cpu, 0);
        return true;
    }
    // OpenAL's strings, which the AL bridge answers no other call for: the
    // implementation's four as an iPhone 5 answers them (iOS 9.0.2; see
    // docs/audio.md), the same whichever backend plays, and the error names
    // OpenAL 1.1 gives -- alengine::StringOf's. The extensions are the list
    // the engine backend's alIsExtensionPresent answers from, so that what a
    // guest reads here and what it is told when it asks agree: this answered
    // none, while the framework said AL_EXT_OFFSET and six more were there. A
    // cell per string, where a guest keeps them. An enum there is no string
    // for is the AL bridge's to answer -- a null, and AL_INVALID_ENUM for the
    // guest's next alGetError, which it keeps -- and is handed to it, as the
    // call may come here first; it was a null and raised nothing.
    if (sym == "_alGetString") {
        const uint32_t which = a.next();
        const char* t = alengine::StringOf(static_cast<int>(which));
        if (!t) {
            std::string why;
            return objc.al().call(sym_name, interpreter, memory, &why);
        }
        ret32(cpu, textCell(std::string("alGetString ") + t, t));
        return true;
    }
    // ALC's: the device names -- a list, each name ending in a null and the
    // list in a second one, when no device is given -- the extensions, and
    // the error names. One device of each kind, since one is all there is.
    // The output device is called what iOS calls it, "Default Audio Device"
    // (an iPhone 5 on iOS 9, tools/devprobe's fw.openal.alcGetString.noDevice).
    if (sym == "_alcGetString") {
        const uint32_t device = a.next(), which = a.next();
        std::string t;
        bool known = true;
        switch (which) {
            case 0x1004: t = "Default Audio Device"; break;  // ALC_DEFAULT_DEVICE_SPECIFIER
            case 0x1005:  // ALC_DEVICE_SPECIFIER
                t = device ? std::string("Default Audio Device")
                           : std::string("Default Audio Device\0", 21);
                break;
            case 0x311: t = "ios32 audio"; break;  // ALC_CAPTURE_DEFAULT_DEVICE_SPECIFIER
            case 0x310:  // ALC_CAPTURE_DEVICE_SPECIFIER
                t = device ? std::string("ios32 audio") : std::string("ios32 audio\0", 12);
                break;
            // The framework's list on either backend, as alcIsExtensionPresent
            // answers it, ALC_EXT_CAPTURE included: on the engine a capture
            // device does not open, which a guest asking for a microphone
            // that is not there already handles. For no device there is no
            // list: a null, as iOS 9 answers it and the framework does today.
            // (It was answered a list all the same, for a guest that searches
            // the answer unchecked; such a guest faults on the device too.)
            case 0x1006:
                if (!device) {
                    ret32(cpu, 0);
                    return true;
                }
                t = alengine::ContextExtensionNames();
                break;
            case 0: t = "No Error"; break;
            case 0xA001: t = "Invalid Device"; break;
            case 0xA002: t = "Invalid Context"; break;
            case 0xA003: t = "Invalid Enum"; break;
            case 0xA004: t = "Invalid Value"; break;
            case 0xA005: t = "Out of Memory"; break;
            default: known = false;
        }
        ret32(cpu, known ? textCell("alcGetString " + std::to_string(which) + (device ? " one" : ""), t) : 0);
        return true;
    }
    if (sym == "__NSGetArgc" || sym == "__NSGetArgv") {
        // One argument, the executable, as a launched app has: a cell for the
        // count and an argv array that ends in a null.
        uint32_t& argc_at = libc_text_cells_["\1argc"];
        uint32_t& argv_at = libc_text_cells_["\1argv"];
        if (!argv_at) {
            const uint32_t path = heap_.alloc(1024);
            const uint32_t vec = heap_.alloc(8);
            argc_at = heap_.alloc(4);
            argv_at = heap_.alloc(4);
            if (path && vec && argc_at && argv_at) {
                const uint32_t size_at = heap_.alloc(4);
                memory.write<uint32_t>(size_at, 1024);
                cpu.r[0] = path;
                cpu.r[1] = size_at;
                std::string why;
                call("__NSGetExecutablePath", interpreter, objc, &why);
                heap_.free(size_at);
                memory.write<uint32_t>(vec, path);
                memory.write<uint32_t>(vec + 4, 0);
                memory.write<uint32_t>(argc_at, 1);
                memory.write<uint32_t>(argv_at, vec);
            }
        }
        ret32(cpu, sym == "__NSGetArgc" ? argc_at : argv_at);
        return true;
    }
    if (sym == "___fpclassify" || sym == "___isinfd" || sym == "___isinff" || sym == "___isnanf") {
        // Darwin's FP_ numbering, which is the host's too.
        const bool single = sym == "___isinff" || sym == "___isnanf";
        const double v = single ? static_cast<double>(a.nextf()) : a.nextd();
        ret32(cpu, sym == "___fpclassify" ? static_cast<uint32_t>(std::fpclassify(v))
                   : sym == "___isnanf"   ? (std::isnan(v) ? 1u : 0u)
                                          : (std::isinf(v) ? 1u : 0u));
        return true;
    }
    if (sym == "_cabsf") {
        // A float complex is two floats, in r0 and r1.
        const float re = a.nextf(), im = a.nextf();
        const float v = hypotf(re, im);
        uint32_t bits;
        memcpy(&bits, &v, 4);
        ret32(cpu, bits);
        return true;
    }
    if (sym == "_backtrace_symbols_fd") {
        // The frames, one line each, into the log: the fd is the guest's
        // stderr in every use there is.
        const uint32_t frames = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        a.next();
        for (int32_t i = 0; i < n && i < 128 && range(frames + 4 * i, 4); ++i)
            NSLog(@"ios32: guest backtrace %d  0x%08x", i, memory.read<uint32_t>(frames + 4 * i));
        return true;
    }
    if (sym == "_ftime") {
        // struct timeb: the seconds, the milliseconds, the zone and the
        // daylight flag -- ten bytes, laid out as the guest's compiler does.
        const uint32_t out = a.next();
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        if (range(out, 10)) {
            memory.write<uint32_t>(out, static_cast<uint32_t>(tv.tv_sec));
            memory.write<uint16_t>(out + 4, static_cast<uint16_t>(tv.tv_usec / 1000));
            memory.write<uint16_t>(out + 6, 0);
            memory.write<uint16_t>(out + 8, 0);
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_getrlimit" || sym == "_setrlimit") {
        // rlimit is two 64-bit counts on both sides. The guest may read the
        // process's limits; changing the launcher's is not its to do, so a
        // set is accepted and dropped.
        //
        // The limits read are a phone's, as an iPhone 5 answered them, not
        // the launcher's: a main thread's stack of 1008 KB (the megabyte, less
        // the 16 KB guard), 950 processes of 1000, and 256 files -- which
        // getdtablesize and sysconf(_SC_OPEN_MAX) already say -- where the Mac
        // gives eight megabytes, thousands and 2560. Everything else is
        // unlimited, and a core file is nothing.
        const int resource = static_cast<int32_t>(a.next());
        const uint32_t at = a.next();
        if (!range(at, 16)) return failWith(EFAULT, UINT32_MAX);
        if (sym == "_setrlimit") { ret32(cpu, 0); return true; }
        constexpr uint64_t kUnlimited = 0x7fffffffffffffffull;  // RLIM_INFINITY
        uint64_t cur = kUnlimited, max = kUnlimited;
        switch (resource) {
            case RLIMIT_CPU:
            case RLIMIT_FSIZE:
            case RLIMIT_DATA:
            case RLIMIT_AS:  // and RLIMIT_RSS, the same number
            case RLIMIT_MEMLOCK: break;
            case RLIMIT_STACK: cur = max = 1032192; break;
            case RLIMIT_CORE: cur = 0; break;
            case RLIMIT_NPROC: cur = 950; max = 1000; break;
            case RLIMIT_NOFILE: cur = 256; break;
            default: return failWith(EINVAL, UINT32_MAX);
        }
        memory.write<uint64_t>(at, cur);
        memory.write<uint64_t>(at + 8, max);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_getservbyname") {
        // A struct servent of four words -- name, aliases, port, protocol --
        // in one cell the next call overwrites, as the real one's is.
        const std::string name = gstr(a.next());
        const uint32_t proto_at = a.next();
        const std::string proto = proto_at ? gstr(proto_at) : std::string();
        struct servent* se = ::getservbyname(name.c_str(), proto_at ? proto.c_str() : nullptr);
        if (!se) { ret32(cpu, 0); return true; }
        uint32_t& cellv = libc_text_cells_["\1servent"];
        if (!cellv) cellv = heap_.alloc(16 + 4 + 64 + 16);
        if (!cellv) { ret32(cpu, 0); return true; }
        const uint32_t text = cellv + 20;
        snprintf(reinterpret_cast<char*>(memory.host(text)), 64, "%s", se->s_name);
        snprintf(reinterpret_cast<char*>(memory.host(text + 64)), 16, "%s", se->s_proto);
        memory.write<uint32_t>(cellv, text);
        memory.write<uint32_t>(cellv + 4, cellv + 16);  // an alias list of none
        memory.write<uint32_t>(cellv + 8, static_cast<uint32_t>(se->s_port));
        memory.write<uint32_t>(cellv + 12, text + 64);
        memory.write<uint32_t>(cellv + 16, 0);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_getservbyport") {
        // getservbyname's other half: the port in network order, and the same
        // one cell for the answer.
        const uint32_t port = a.next();
        const uint32_t proto_at = a.next();
        const std::string proto = proto_at ? gstr(proto_at) : std::string();
        struct servent* se = ::getservbyport(static_cast<int>(port), proto_at ? proto.c_str() : nullptr);
        if (!se) { ret32(cpu, 0); return true; }
        uint32_t& cellv = libc_text_cells_["\1servent"];
        if (!cellv) cellv = heap_.alloc(16 + 4 + 64 + 16);
        if (!cellv) { ret32(cpu, 0); return true; }
        const uint32_t text = cellv + 20;
        snprintf(reinterpret_cast<char*>(memory.host(text)), 64, "%s", se->s_name);
        snprintf(reinterpret_cast<char*>(memory.host(text + 64)), 16, "%s", se->s_proto);
        memory.write<uint32_t>(cellv, text);
        memory.write<uint32_t>(cellv + 4, cellv + 16);
        memory.write<uint32_t>(cellv + 8, static_cast<uint32_t>(se->s_port));
        memory.write<uint32_t>(cellv + 12, text + 64);
        memory.write<uint32_t>(cellv + 16, 0);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_fchflags") {
        const uint32_t fd = a.next(), flags = a.next();
        if (!ownFd(fd)) return failWith(EBADF, UINT32_MAX);
        if (::fchflags(static_cast<int>(fd), flags) != 0) return failWith(errno, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_index") {
        cpu.r[0] = a.next();
        cpu.r[1] = a.next();
        return call("_strchr", interpreter, objc, err);
    }
    if (sym == "_lockf" || sym == "_posix_madvise" || sym == "_issetugid") {
        // Advisory, and this side holds no other process to contend with.
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_putenv") {
        // The string itself becomes the variable, so the value is a pointer
        // into it -- which is what a later getenv answers.
        const uint32_t str = a.next();
        const std::string whole = gstr(str);
        const size_t eq = whole.find('=');
        if (eq == std::string::npos || eq == 0) return failWith(EINVAL, UINT32_MAX);
        env_[whole.substr(0, eq)] = str + static_cast<uint32_t>(eq) + 1;
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_res_9_ninit" || sym == "_res_9_init" || sym == "_res_9_ndestroy") {
        // The resolver state is the host's, read by res_9_getservers; the
        // guest's own copy is left as it brought it.
        if (sym != "_res_9_init") a.next();
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_valloc" || sym == "_NSAllocateMemoryPages") {
        // Page-aligned and, for the Foundation spelling, zeroed: a block of
        // its own, as the device's szone_valloc made one -- a small size's on
        // a page, 512 bytes for one byte, and a large one whole pages (an
        // iPhone 5 on iOS 9.0.2, libc.malloc.valloc:<n>).
        const uint32_t size = a.next();
        const uint32_t p = heap_.valloc(size);
        if (!p) return failWith(ENOMEM, 0);
        if (sym == "_NSAllocateMemoryPages" && range(p, size)) memset(memory.host(p), 0, size);
        ret32(cpu, p);
        return true;
    }
    if (sym == "_NSDeallocateMemoryPages") {
        cpu.r[0] = a.next();
        return call("_free", interpreter, objc, err);
    }
    if (sym == "_vdprintf") {
        // printf into a descriptor: formatted here and written there.
        const uint32_t fd = a.next();
        const std::string fmt = gstr(a.next());
        const uint32_t ap = a.next();
        auto words = [&memory, cursor = ap]() mutable -> uint32_t {
            const uint32_t v = memory.regionEnd(cursor) >= cursor + 4 ? memory.read<uint32_t>(cursor) : 0;
            cursor += 4;
            return v;
        };
        GuestFormat how;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = formatGuest(memory, fmt, words, &how);
        if (how.failed) return failWith(EILSEQ, UINT32_MAX);
        const uint32_t buf = heap_.alloc(static_cast<uint32_t>(text.size()) + 1);
        if (!buf) return failWith(ENOMEM, UINT32_MAX);
        memory.writeBytes(buf, text.data(), text.size());
        cpu.r[0] = fd;
        cpu.r[1] = buf;
        cpu.r[2] = static_cast<uint32_t>(text.size());
        const bool ok = call("_write", interpreter, objc, err);
        heap_.free(buf);
        return ok;
    }
    if (sym == "_OSAtomicEnqueue" || sym == "_OSAtomicDequeue") {
        // A LIFO list threaded through each element at `offset`, its head the
        // first word of the OSQueueHead.
        const bool enq = sym == "_OSAtomicEnqueue";
        const uint32_t head = a.next();
        const uint32_t item = enq ? a.next() : 0;
        const uint32_t offset = a.next();
        if (!range(head, 8)) { ret32(cpu, 0); return true; }
        if (enq) {
            if (range(item + offset, 4)) {
                memory.write<uint32_t>(item + offset, memory.read<uint32_t>(head));
                memory.write<uint32_t>(head, item);
            }
            return true;
        }
        const uint32_t first = memory.read<uint32_t>(head);
        if (first && range(first + offset, 4)) memory.write<uint32_t>(head, memory.read<uint32_t>(first + offset));
        ret32(cpu, first);
        return true;
    }
    if (sym == "___atomic_load" || sym == "___atomic_store" || sym == "___atomic_compare_exchange") {
        // libatomic's generic forms, by size. One section runs guest code at a
        // time, so a copy is atomic with respect to every other guest thread.
        const uint32_t size = a.next(), at = a.next();
        if (sym == "___atomic_compare_exchange") {
            const uint32_t expected = a.next(), desired = a.next();
            if (!range(at, size) || !range(expected, size) || !range(desired, size)) {
                ret32(cpu, 0);
                return true;
            }
            const bool same = memcmp(memory.host(at), memory.host(expected), size) == 0;
            if (same) memmove(memory.host(at), memory.host(desired), size);
            else memmove(memory.host(expected), memory.host(at), size);
            ret32(cpu, same ? 1 : 0);
            return true;
        }
        const uint32_t other = a.next();
        if (range(at, size) && range(other, size)) {
            if (sym == "___atomic_load") memmove(memory.host(other), memory.host(at), size);
            else memmove(memory.host(at), memory.host(other), size);
        }
        return true;
    }
    if (sym == "_fopen$DARWIN_EXTSN") {
        const uint32_t path = a.next(), mode = a.next();
        cpu.r[0] = path;
        cpu.r[1] = mode;
        return call("_fopen", interpreter, objc, err);
    }
    if (sym == "_select$DARWIN_EXTSN") {
        return call("_select", interpreter, objc, err);
    }
    if (sym == "_newlocale" || sym == "_freelocale" || sym == "_duplocale") {
        // Every locale here is the C one, so a locale_t is a token that names
        // it; the *_l functions ignore theirs.
        if (sym == "_freelocale") {
            a.next();
            ret32(cpu, 0);
            return true;
        }
        ret32(cpu, 0xC10CA1E0u);
        return true;
    }
    if (sym == "_mbrtowc") {
        // The C locale's: one byte, one character.
        const uint32_t pwc = a.next(), s = a.next(), n = a.next();
        if (!s) { ret32(cpu, 0); return true; }
        if (!n) { ret32(cpu, static_cast<uint32_t>(-2)); return true; }
        const uint8_t c = range(s, 1) ? memory.read<uint8_t>(s) : 0;
        if (pwc && range(pwc, 4)) memory.write<uint32_t>(pwc, c);
        ret32(cpu, c ? 1 : 0);
        return true;
    }
    if (sym == "_mbsrtowcs") {
        const uint32_t dst = a.next(), src_at = a.next(), len = a.next();
        const uint32_t src = range(src_at, 4) ? memory.read<uint32_t>(src_at) : 0;
        if (!src) { ret32(cpu, 0); return true; }
        const std::string text = gstr(src);
        if (!dst) { ret32(cpu, static_cast<uint32_t>(text.size())); return true; }
        uint32_t i = 0;
        for (; i < len && i < text.size() && range(dst + 4 * i, 4); ++i)
            memory.write<uint32_t>(dst + 4 * i, static_cast<uint8_t>(text[i]));
        if (i < len && i == text.size()) {
            if (range(dst + 4 * i, 4)) memory.write<uint32_t>(dst + 4 * i, 0);
            memory.write<uint32_t>(src_at, 0);  // the whole string, terminator and all
        } else {
            memory.write<uint32_t>(src_at, src + i);
        }
        ret32(cpu, i);
        return true;
    }
    if (sym == "_pathconf") {
        std::string path = gstr(a.next());
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        const int name = static_cast<int32_t>(a.next());
        // The device's volume's answers where they are not the host's
        // (hfsPathconf).
        const long v = hfsPathconf(name, ::pathconf(path.c_str(), name));
        if (v < 0) return failWith(errno, UINT32_MAX);
        ret32(cpu, static_cast<uint32_t>(v));
        return true;
    }
    if (sym == "_stpcpy") {
        const uint32_t dst = a.next(), src = a.next();
        const std::string s = gstr(src);
        if (!range(dst, s.size() + 1)) return bail("stpcpy");
        memory.writeBytes(dst, s.c_str(), s.size() + 1);
        ret32(cpu, dst + static_cast<uint32_t>(s.size()));
        return true;
    }
    if (sym == "_swab") {
        const uint32_t from = a.next(), to = a.next();
        const int32_t n = static_cast<int32_t>(a.next());
        if (n > 1 && range(from, n) && range(to, n)) {
            std::vector<uint8_t> tmp(memory.host(from), memory.host(from) + n);
            for (int32_t i = 0; i + 1 < n; i += 2) {
                memory.write<uint8_t>(to + i, tmp[i + 1]);
                memory.write<uint8_t>(to + i + 1, tmp[i]);
            }
        }
        return true;
    }
    if (sym == "_bootstrap_look_up") {
        // No Mach service is reachable from a guest; BOOTSTRAP_UNKNOWN_SERVICE,
        // and no port.
        a.next();
        a.next();
        const uint32_t out = a.next();
        if (range(out, 4)) memory.write<uint32_t>(out, 0);
        ret32(cpu, 1102);
        return true;
    }
    if (sym == "_host_processor_info") {
        // (host, flavor, &count, &info, &info_count) for the CPU load the
        // guest's own meter reads: two processors, each four tick counts --
        // user, system, idle, nice -- as the host has them.
        a.next();
        const uint32_t flavor = a.next(), count_at = a.next(), info_at = a.next(), n_at = a.next();
        if (flavor != 2 /* PROCESSOR_CPU_LOAD_INFO */) { ret32(cpu, 4); return true; }
        natural_t cpus = 0;
        processor_info_array_t info = nullptr;
        mach_msg_type_number_t n = 0;
        const kern_return_t kr = ::host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                                       &cpus, &info, &n);
        const uint32_t guest_cpus = 2;
        const uint32_t arr = heap_.alloc(guest_cpus * 16);
        if (arr) {
            for (uint32_t c = 0; c < guest_cpus; ++c)
                for (uint32_t k = 0; k < 4; ++k)
                    memory.write<uint32_t>(arr + 16 * c + 4 * k,
                                        kr == KERN_SUCCESS && c < cpus ? static_cast<uint32_t>(info[4 * c + k]) : 0);
        }
        if (kr == KERN_SUCCESS && info)
            vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(info), n * sizeof(integer_t));
        if (range(count_at, 4)) memory.write<uint32_t>(count_at, guest_cpus);
        if (range(info_at, 4)) memory.write<uint32_t>(info_at, arr);
        if (range(n_at, 4)) memory.write<uint32_t>(n_at, guest_cpus * 4);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_nftw" || sym == "_ftw") {
        // The tree walked here and each entry handed to the guest's function
        // as the real one would: the path, its stat, the kind, and for nftw
        // the base and level. A callback that answers non-zero ends the walk
        // with that answer. The descriptor budget is beside the point, since
        // nothing is held open across a callback.
        const bool extended = sym == "_nftw";
        const std::string root = gstr(a.next());
        const uint32_t fn = a.next();
        a.next();
        const uint32_t flags = extended ? a.next() : 0;
        // Darwin's numbering, spelled out so the guest's is what is written.
        constexpr int32_t kF = 0, kD = 1, kDNR = 2, kDP = 3, kNS = 4, kSL = 5, kSLN = 6;
        const bool phys = flags & 0x01, depth_first = flags & 0x04;
        std::string host_root = root;
        if (std::string sys; guestSystemPath(root, &sys)) host_root = sys;
        const uint32_t block = heap_.alloc(PATH_MAX + kGuestStatSize + 8);
        if (!block || !fn) {
            if (block) heap_.free(block);
            return failWith(block ? EINVAL : ENOMEM, UINT32_MAX);
        }
        const uint32_t path_at = block, stat_at = block + PATH_MAX, ftw_at = stat_at + kGuestStatSize;
        std::string why;
        bool broke = false;
        auto report = [&](const std::string& path, const struct stat* st, int32_t kind, int32_t level) -> int32_t {
            const size_t n = std::min<size_t>(path.size(), PATH_MAX - 1);
            memory.writeBytes(path_at, path.data(), n);
            memory.write<uint8_t>(path_at + static_cast<uint32_t>(n), 0);
            if (st) writeGuestStat(memory, stat_at, *st);
            else memset(memory.host(stat_at), 0, kGuestStatSize);
            const size_t slash = path.find_last_of('/', n ? n - 1 : 0);
            memory.write<int32_t>(ftw_at, slash == std::string::npos || slash + 1 >= n ? 0
                                                                                     : static_cast<int32_t>(slash + 1));
            memory.write<int32_t>(ftw_at + 4, level);
            uint64_t r = 0;
            const std::vector<uint32_t> args =
                extended ? std::vector<uint32_t>{path_at, stat_at, static_cast<uint32_t>(kind), ftw_at}
                         : std::vector<uint32_t>{path_at, stat_at, static_cast<uint32_t>(kind)};
            if (!objc.callGuestPointer(fn, args, {}, &r, &why)) {
                broke = true;
                return -1;
            }
            return static_cast<int32_t>(r);
        };
        std::function<int32_t(const std::string&, const std::string&, int32_t)> walk =
            [&](const std::string& guest, const std::string& host, int32_t level) -> int32_t {
            struct stat st;
            if ((phys ? ::lstat(host.c_str(), &st) : ::stat(host.c_str(), &st)) != 0) {
                struct stat link;
                if (!phys && ::lstat(host.c_str(), &link) == 0 && S_ISLNK(link.st_mode))
                    return report(guest, &link, kSLN, level);
                return report(guest, nullptr, kNS, level);
            }
            if (S_ISLNK(st.st_mode)) return report(guest, &st, kSL, level);
            if (!S_ISDIR(st.st_mode)) return report(guest, &st, kF, level);
            DIR* d = ::opendir(host.c_str());
            if (!d) return report(guest, &st, kDNR, level);
            if (!depth_first) {
                if (const int32_t r = report(guest, &st, kD, level)) {
                    ::closedir(d);
                    return r;
                }
            }
            std::vector<std::string> names;
            while (struct dirent* e = ::readdir(d)) {
                if (strcmp(e->d_name, ".") && strcmp(e->d_name, "..")) names.emplace_back(e->d_name);
            }
            ::closedir(d);
            for (const std::string& name : names) {
                const std::string sep = !guest.empty() && guest.back() == '/' ? "" : "/";
                if (const int32_t r = walk(guest + sep + name, host + sep + name, level + 1)) return r;
            }
            return depth_first ? report(guest, &st, kDP, level) : 0;
        };
        const int32_t answer = walk(root, host_root, 0);
        heap_.free(block);
        if (broke) {
            if (err) *err = std::string(sym.c_str() + 1) + "'s callback: " + why;
            return false;
        }
        ret32(cpu, static_cast<uint32_t>(answer));
        return true;
    }
    // tmpnam's name with the caller's say in it, in a block of the guest's
    // heap that the caller frees. The directory is TMPDIR's first, as Darwin's
    // is -- the guest's own temporary directory, which is what TMPDIR is for
    // it -- and the one the caller names only when that cannot be had; the
    // prefix is up to five characters of the caller's.
    if (sym == "_tempnam") {
        const uint32_t dir_at = a.next(), pfx_at = a.next();
        std::string dir = objc.guestHome().empty()
                              ? std::string(NSTemporaryDirectory().fileSystemRepresentation)
                              : objc.guestHome() + "/tmp";
        ::mkdir(dir.c_str(), 0755);
        struct stat st;
        if ((::stat(dir.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) && dir_at) dir = gstr(dir_at);
        while (dir.size() > 1 && dir.back() == '/') dir.pop_back();
        const std::string pfx = pfx_at ? gstr(pfx_at).substr(0, 5) : std::string("tmp.");
        std::string name;
        for (int tries = 0; tries < 64; ++tries) {
            char tail[16];
            snprintf(tail, sizeof tail, "%08x", arc4random());
            name = dir + "/" + pfx + tail;
            if (::lstat(name.c_str(), &st) != 0) break;
        }
        const uint32_t out = heap_.alloc(static_cast<uint32_t>(name.size()) + 1);
        if (!out) return failWith(ENOMEM, 0);
        memory.writeBytes(out, name.c_str(), name.size() + 1);
        ret32(cpu, out);
        return true;
    }
    if (sym == "_tmpnam") {
        // A name in the guest's own temporary directory that nothing has yet,
        // into the caller's L_tmpnam bytes or a cell of this call's own. The
        // directory is the one NSTemporaryDirectory answers the guest, made
        // here if nothing has asked for it yet, since the name is no use
        // otherwise; the harness, which has no container, uses the host's.
        const uint32_t into = a.next();
        std::string dir = objc.guestHome().empty()
                              ? std::string(NSTemporaryDirectory().fileSystemRepresentation)
                              : objc.guestHome() + "/tmp";
        while (dir.size() > 1 && dir.back() == '/') dir.pop_back();
        ::mkdir(dir.c_str(), 0755);
        std::string name;
        for (int tries = 0; tries < 64; ++tries) {
            char tail[16];
            snprintf(tail, sizeof tail, "tmp.%08x", arc4random());
            name = dir + "/" + tail;
            struct stat st;
            if (::lstat(name.c_str(), &st) != 0) break;
        }
        // L_tmpnam is 1024 on Darwin.
        uint32_t& own = libc_text_cells_["\1tmpnam"];
        if (!into && !own) own = heap_.alloc(1024);
        const uint32_t out = into ? into : own;
        if (!out || !range(out, name.size() + 1)) { ret32(cpu, 0); return true; }
        memory.writeBytes(out, name.c_str(), name.size() + 1);
        ret32(cpu, out);
        return true;
    }
    if (sym == "_getipnodebyname" || sym == "_freehostent") {
        // The resolver's answer, as gethostbyname2 gives it, copied into one
        // block the caller owns -- which is what lets freehostent be a free.
        const uint32_t first = a.next();
        if (sym == "_freehostent") {
            if (first) heap_.free(first);
            return true;
        }
        const uint32_t family = a.next();
        a.next();  // the AI_ flags: the mapped and configured forms are the plain one here
        const uint32_t error_at = a.next();
        cpu.r[0] = first;
        cpu.r[1] = family;
        if (!call("_gethostbyname2", interpreter, objc, err)) return false;
        const uint32_t found = cpu.r[0];
        auto failed = [&](int32_t code) {
            if (range(error_at, 4)) memory.write<int32_t>(error_at, code);
            ret32(cpu, 0);
            return true;
        };
        if (!found) return failed(h_errno_cell_ ? memory.read<int32_t>(h_errno_cell_) : HOST_NOT_FOUND);
        auto vec = [&](uint32_t at) {
            std::vector<uint32_t> v;
            for (uint32_t p = at; p && range(p, 4) && memory.read<uint32_t>(p) && v.size() < 64; p += 4)
                v.push_back(memory.read<uint32_t>(p));
            return v;
        };
        const std::string hname = memory.read<uint32_t>(found) ? gstr(memory.read<uint32_t>(found)) : std::string();
        const std::vector<uint32_t> aliases = vec(memory.read<uint32_t>(found + 4));
        const std::vector<uint32_t> addrs = vec(memory.read<uint32_t>(found + 16));
        const uint32_t length = memory.read<uint32_t>(found + 12);
        std::vector<std::string> alias_text;
        uint32_t size = 20 + 4 * static_cast<uint32_t>(aliases.size() + addrs.size() + 2) +
                        static_cast<uint32_t>(hname.size()) + 1 + length * static_cast<uint32_t>(addrs.size());
        for (uint32_t p : aliases) {
            alias_text.push_back(gstr(p));
            size += static_cast<uint32_t>(alias_text.back().size()) + 1;
        }
        const uint32_t out = heap_.alloc(size);
        if (!out) return failed(NO_RECOVERY);
        const uint32_t alias_vec = out + 20;
        const uint32_t addr_vec = alias_vec + 4 * static_cast<uint32_t>(aliases.size() + 1);
        uint32_t text = addr_vec + 4 * static_cast<uint32_t>(addrs.size() + 1);
        auto put = [&](const void* bytes, uint32_t n) {
            const uint32_t at = text;
            memory.writeBytes(at, bytes, n);
            text += n;
            return at;
        };
        memory.write<uint32_t>(out, put(hname.c_str(), static_cast<uint32_t>(hname.size()) + 1));
        memory.write<uint32_t>(out + 4, alias_vec);
        memory.write<uint32_t>(out + 8, memory.read<uint32_t>(found + 8));
        memory.write<uint32_t>(out + 12, length);
        memory.write<uint32_t>(out + 16, addr_vec);
        for (size_t i = 0; i < alias_text.size(); ++i)
            memory.write<uint32_t>(alias_vec + 4 * static_cast<uint32_t>(i),
                                put(alias_text[i].c_str(), static_cast<uint32_t>(alias_text[i].size()) + 1));
        memory.write<uint32_t>(alias_vec + 4 * static_cast<uint32_t>(aliases.size()), 0);
        for (size_t i = 0; i < addrs.size(); ++i) {
            std::vector<uint8_t> bytes(length);
            if (range(addrs[i], length)) memcpy(bytes.data(), memory.host(addrs[i]), length);
            memory.write<uint32_t>(addr_vec + 4 * static_cast<uint32_t>(i), put(bytes.data(), length));
        }
        memory.write<uint32_t>(addr_vec + 4 * static_cast<uint32_t>(addrs.size()), 0);
        if (range(error_at, 4)) memory.write<int32_t>(error_at, 0);
        ret32(cpu, out);
        return true;
    }
