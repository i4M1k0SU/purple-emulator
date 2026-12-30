// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the names that came later: NSDecimal, CFURL's character sets and the resolver.
    // NSDecimal's arithmetic. The struct is twenty bytes on both sides -- a
    // word of bitfields, then eight 16-bit digits -- and every one of these
    // takes it by pointer, so each is copied in, worked on by Foundation's own
    // and copied back out: the rounding and the errors are the real ones.
    if (sym == "_NSDecimalAdd" || sym == "_NSDecimalSubtract" || sym == "_NSDecimalMultiply" ||
        sym == "_NSDecimalDivide" || sym == "_NSDecimalPower" || sym == "_NSDecimalMultiplyByPowerOf10" ||
        sym == "_NSDecimalRound" || sym == "_NSDecimalNormalize" || sym == "_NSDecimalCompare" ||
        sym == "_NSDecimalCompact" || sym == "_NSDecimalCopy" || sym == "_NSDecimalString") {
        static_assert(sizeof(NSDecimal) == 20, "NSDecimal is the guest's twenty bytes");
        constexpr uint32_t kDec = sizeof(NSDecimal);
        auto load = [&](uint32_t at, NSDecimal* d) {
            if (!range(at, kDec)) return false;
            memcpy(d, memory.host(at), kDec);
            return true;
        };
        auto store = [&](uint32_t at, const NSDecimal& d) { memcpy(memory.host(at), &d, kDec); };
        const uint32_t first = a.next(), second = a.next();
        NSDecimal x{}, y{}, z{};
        if (sym == "_NSDecimalCompact") {
            if (!load(first, &x)) return bail("NSDecimalCompact");
            NSDecimalCompact(&x);
            store(first, x);
            return true;
        }
        if (sym == "_NSDecimalCopy") {
            if (!load(second, &x) || !range(first, kDec)) return bail("NSDecimalCopy");
            store(first, x);
            return true;
        }
        if (sym == "_NSDecimalString") {
            if (!load(first, &x)) return bail("NSDecimalString");
            NSString* text = NSDecimalString(&x, second ? (id)objc.objectFor(second) : nil);
            ret32(cpu, text ? objc.handleFor((void*)text) : 0);
            return true;
        }
        if (sym == "_NSDecimalCompare") {
            if (!load(first, &x) || !load(second, &y)) return bail("NSDecimalCompare");
            ret32(cpu, static_cast<uint32_t>(static_cast<int32_t>(NSDecimalCompare(&x, &y))));
            return true;
        }
        if (sym == "_NSDecimalNormalize") {
            const auto mode = static_cast<NSRoundingMode>(a.next());
            if (!load(first, &x) || !load(second, &y)) return bail("NSDecimalNormalize");
            const NSCalculationError e = NSDecimalNormalize(&x, &y, mode);
            store(first, x);
            store(second, y);
            ret32(cpu, static_cast<uint32_t>(e));
            return true;
        }
        // (result, number, n, mode) for the three that take a count; the
        // power of ten is a short, so its register is read as one.
        const bool counted = sym == "_NSDecimalPower" || sym == "_NSDecimalMultiplyByPowerOf10" ||
                             sym == "_NSDecimalRound";
        const uint32_t third = a.next();
        const auto mode = static_cast<NSRoundingMode>(a.next());
        if (!range(first, kDec) || !load(second, &x) || (!counted && !load(third, &y)))
            return bail(sym.c_str() + 1);
        NSCalculationError e = NSCalculationNoError;
        if (sym == "_NSDecimalRound") {
            NSDecimalRound(&z, &x, static_cast<int32_t>(third), mode);
        } else if (sym == "_NSDecimalPower") {
            e = NSDecimalPower(&z, &x, third, mode);
        } else if (sym == "_NSDecimalMultiplyByPowerOf10") {
            e = NSDecimalMultiplyByPowerOf10(&z, &x, static_cast<int16_t>(third), mode);
        } else if (sym == "_NSDecimalAdd") {
            e = NSDecimalAdd(&z, &x, &y, mode);
        } else if (sym == "_NSDecimalSubtract") {
            e = NSDecimalSubtract(&z, &x, &y, mode);
        } else if (sym == "_NSDecimalMultiply") {
            e = NSDecimalMultiply(&z, &x, &y, mode);
        } else {
            e = NSDecimalDivide(&z, &x, &y, mode);
        }
        store(first, z);
        ret32(cpu, static_cast<uint32_t>(e));
        return true;
    }
    // CoreFoundation's own names for the sets NSCharacterSet publishes as
    // URL...AllowedCharacterSet: the same objects, and a Get, so the guest
    // takes no reference.
    if (sym == "__CFURLComponentsGetURLFragmentAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLHostAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLPasswordAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLPathAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLQueryAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLUserAllowedCharacterSet") {
        NSCharacterSet* set = sym == "__CFURLComponentsGetURLFragmentAllowedCharacterSet"
                                  ? NSCharacterSet.URLFragmentAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLHostAllowedCharacterSet"
                                  ? NSCharacterSet.URLHostAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLPasswordAllowedCharacterSet"
                                  ? NSCharacterSet.URLPasswordAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLPathAllowedCharacterSet"
                                  ? NSCharacterSet.URLPathAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLQueryAllowedCharacterSet"
                                  ? NSCharacterSet.URLQueryAllowedCharacterSet
                                  : NSCharacterSet.URLUserAllowedCharacterSet;
        ret32(cpu, objc.handleFor((void*)set));
        return true;
    }
    // A data symbol by name, which is how an app of this era weak-links a
    // constant: dlsym's answers, in dlsym's order -- the variable the guest's
    // own imports were bound to, a cell for a constant the bridge knows, the
    // guest's own exports, any other variable -- whichever bundle is named, since every one of
    // those is the guest's view of the name.
    if (sym == "_CFBundleGetDataPointerForName") {
        a.next();
        auto name_obj = (NSString*)objc.objectFor(a.next());
        const std::string name = name_obj.UTF8String ?: "";
        uint32_t at = 0;
        if (!name.empty()) {
            at = objc.boundDataSymbolAddress(("_" + name).c_str());
            if (!at) at = objc.namedObjectCell(name.c_str());
            size_t place = 0;
            for (const auto& [img, slide] : interpreter.loaderRef().images()) {
                if (at) break;
                if (!ownLibraryIsSeen(place++, interpreter.loaderRef())) continue;
                const ImageExport* e = img->exports();
                for (uint32_t i = 0; i < img->exportCount() && !at; ++i) {
                    const std::string_view x = img->str(e[i].sym_off);
                    if (x.size() > 1 && x[0] == '_' && x.substr(1) == name) at = e[i].addr + slide;
                }
            }
            if (!at) at = objc.variableNamed(name);
        }
        ret32(cpu, at);
        return true;
    }
    // ---- the resolver's message parsing, over the guest's own bytes
    //
    // An ns_msg is pointers into the message and the counts, which the
    // guest's ns_msg_count macro reads where it lies: so the guest's copy is
    // the record, written in its own layout -- _msg, _eom, the id, the flags,
    // four counts, four section pointers, the section, the record number and
    // the cursor, forty-eight bytes -- and turned back into the host's for
    // each call. An ns_rr is the name, two shorts, the TTL, the data length
    // and a pointer into the message: 1044 bytes here.
    if (sym == "_res_9_ns_initparse" || sym == "_res_9_ns_parserr" || sym == "_res_9_ns_get16" ||
        sym == "_res_9_ns_name_uncompress" || sym == "_res_9_search") {
        static void* resolv = dlopen("/usr/lib/libresolv.9.dylib", RTLD_LAZY);
        auto entry = [&](const char* name) { return resolv ? dlsym(resolv, name) : nullptr; };
        const uint8_t* base = memory.host(0);
        auto toGuest = [&](const u_char* p) { return p ? static_cast<uint32_t>(p - base) : 0u; };
        auto toHost = [&](uint32_t g) { return g ? static_cast<const u_char*>(memory.host(g)) : nullptr; };
        constexpr uint32_t kGuestNsMsg = 48;
        auto loadMsg = [&](uint32_t at, ns_msg* m) {
            *m = {};
            m->_msg = toHost(memory.read<uint32_t>(at));
            m->_eom = toHost(memory.read<uint32_t>(at + 4));
            m->_id = memory.read<uint16_t>(at + 8);
            m->_flags = memory.read<uint16_t>(at + 10);
            for (int i = 0; i < 4; ++i) m->_counts[i] = memory.read<uint16_t>(at + 12 + 2 * i);
            for (int i = 0; i < 4; ++i) m->_sections[i] = toHost(memory.read<uint32_t>(at + 20 + 4 * i));
            m->_sect = static_cast<ns_sect>(memory.read<int32_t>(at + 36));
            m->_rrnum = memory.read<int32_t>(at + 40);
            m->_msg_ptr = toHost(memory.read<uint32_t>(at + 44));
        };
        auto storeMsg = [&](uint32_t at, const ns_msg& m) {
            memory.write<uint32_t>(at, toGuest(m._msg));
            memory.write<uint32_t>(at + 4, toGuest(m._eom));
            memory.write<uint16_t>(at + 8, m._id);
            memory.write<uint16_t>(at + 10, m._flags);
            for (int i = 0; i < 4; ++i) memory.write<uint16_t>(at + 12 + 2 * i, m._counts[i]);
            for (int i = 0; i < 4; ++i) memory.write<uint32_t>(at + 20 + 4 * i, toGuest(m._sections[i]));
            memory.write<int32_t>(at + 36, m._sect);
            memory.write<int32_t>(at + 40, m._rrnum);
            memory.write<uint32_t>(at + 44, toGuest(m._msg_ptr));
        };
        if (sym == "_res_9_ns_get16") {
            const uint32_t at = a.next();
            ret32(cpu, range(at, 2) ? (uint32_t(memory.read<uint8_t>(at)) << 8) | memory.read<uint8_t>(at + 1) : 0);
            return true;
        }
        if (sym == "_res_9_ns_initparse") {
            auto fn = (int (*)(const u_char*, int, ns_msg*))entry("res_9_ns_initparse");
            const uint32_t msg = a.next();
            const int32_t len = static_cast<int32_t>(a.next());
            const uint32_t out = a.next();
            if (len < 0 || !range(msg, static_cast<uint32_t>(len)) || !range(out, kGuestNsMsg) || !fn)
                return failWith(EMSGSIZE, UINT32_MAX);
            ns_msg m;
            if (fn(toHost(msg), len, &m) != 0) return failWith(errno ? errno : EMSGSIZE, UINT32_MAX);
            storeMsg(out, m);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_res_9_ns_parserr") {
            auto fn = (int (*)(ns_msg*, ns_sect, int, ns_rr*))entry("res_9_ns_parserr");
            const uint32_t handle = a.next();
            const int32_t section = static_cast<int32_t>(a.next()), rrnum = static_cast<int32_t>(a.next());
            const uint32_t out = a.next();
            constexpr uint32_t kGuestNsRr = 1044;
            if (!range(handle, kGuestNsMsg) || !range(out, kGuestNsRr) || !fn) return failWith(EINVAL, UINT32_MAX);
            ns_msg m;
            loadMsg(handle, &m);
            ns_rr rr;
            if (fn(&m, static_cast<ns_sect>(section), rrnum, &rr) != 0) return failWith(errno ? errno : ENODEV, UINT32_MAX);
            storeMsg(handle, m);
            memory.writeBytes(out, rr.name, sizeof rr.name);
            memory.write<uint16_t>(out + 1026, rr.type);
            memory.write<uint16_t>(out + 1028, rr.rr_class);
            memory.write<uint32_t>(out + 1032, rr.ttl);
            memory.write<uint16_t>(out + 1036, rr.rdlength);
            memory.write<uint32_t>(out + 1040, toGuest(rr.rdata));
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_res_9_ns_name_uncompress") {
            auto fn = (int (*)(const u_char*, const u_char*, const u_char*, char*, size_t))
                entry("res_9_ns_name_uncompress");
            const uint32_t msg = a.next(), eom = a.next(), src = a.next(), dst = a.next(), size = a.next();
            if (!fn || eom < msg || !range(msg, eom - msg) || src < msg || src > eom || !range(dst, size))
                return failWith(EMSGSIZE, UINT32_MAX);
            const int n = fn(toHost(msg), toHost(eom), toHost(src), reinterpret_cast<char*>(memory.host(dst)), size);
            if (n < 0) return failWith(EMSGSIZE, UINT32_MAX);
            ret32(cpu, static_cast<uint32_t>(n));
            return true;
        }
        // (state, name, class, type, answer, length): the guest's state is
        // not read, as res_9_getservers does not; the host's own default is.
        auto ninit = (int (*)(res_state))entry("res_9_ninit");
        auto search = (int (*)(res_state, const char*, int, int, u_char*, int))entry("res_9_nsearch");
        auto ndestroy = (void (*)(res_state))entry("res_9_ndestroy");
        a.next();
        const std::string name = gstr(a.next());
        const int32_t klass = static_cast<int32_t>(a.next()), type = static_cast<int32_t>(a.next());
        const uint32_t answer = a.next();
        const int32_t len = static_cast<int32_t>(a.next());
        if (!ninit || !search || len <= 0 || !range(answer, static_cast<uint32_t>(len))) return failWith(EINVAL, UINT32_MAX);
        struct __res_state state;
        memset(&state, 0, sizeof state);
        if (ninit(&state) != 0) return failWith(ENETDOWN, UINT32_MAX);
        const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
        const int n = search(&state, name.c_str(), klass, type, memory.host(answer), len);
        objc.regainGuestTurn(lent);
        if (ndestroy) ndestroy(&state);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
