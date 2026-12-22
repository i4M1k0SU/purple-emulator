// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: atexit and the guards, libc++'s out-of-line pieces, and the first of libstdc++'s std::string.
    // Destructors registered to run at exit. Nothing here records them,
    // because nothing here will ever call them: a guest session ends by having
    // its world taken away, not by returning from main, and running a global
    // destructor at that point would be re-entering a guest that has stopped.
    // Answering zero is what the C++ runtime needs to carry on.
    // `_atexit_b` is the same promise made with a block instead of a function
    // pointer, and gets the same answer for the same reason.
    case 157: {
    if (sym == "___cxa_atexit" || sym == "_atexit" || sym == "_atexit_b" ||
        sym == "___cxa_finalize") {
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 158
    // std::ios_base::Init is the object whose construction sets up cin, cout
    // and cerr. The guest gets neither -- its iostreams are libstdc++'s and
    // that is not here -- but its constructor runs from static initialisation
    // in anything that includes <iostream>, so refusing it stops the app
    // before main over a facility it very likely never uses.
    case 158: {
    if (sym == "__ZNSt8ios_base4InitC1Ev" || sym == "__ZNSt8ios_base4InitD1Ev") {
        return true;
    }
    }  // and on into case 159
    // Not here: libc++'s std::mutex and std::recursive_mutex, std::call_once,
    // and the guards of function-local statics. Each has to keep a second
    // guest thread out while a first is inside, which needs to know which
    // context is asking and to wait without holding the bridge, and only the
    // ObjC bridge can do either. The mutexes and call_once are names in its
    // kCxxSync table, which every trap consults before any bridge is asked,
    // so they are the guest's own mutex and dispatch_once_f; the guards are
    // answered beside dispatch_once, whose gate they share.
    //
    // What was here was written when the guest's threads took turns on one
    // context: nothing for a lock and "free" for a try, which no trap reached
    // once kCxxSync named std::mutex (IOS32_GUEST_MUTEX=0 included, where the
    // alias's pthread call is the no-op); a call_once that marked its flag
    // done before it ran the function, so that a second thread went on with
    // what the function had not finished making; and an abort for the guard.
    case 159: {
    }  // and on into case 160
    case 160: {
    }  // and on into case 161
    case 161: {
    }  // and on into case 162
    case 162: {
    }  // and on into case 163
    // compiler-rt's 128-bit divide, which Swift's integer overflow checks
    // reach. Two pairs in, one pair out.
    case 163: {
    if (sym == "___divti3" || sym == "___udivti3") {
        const uint64_t alo = a.next64(), ahi = a.next64();
        const uint64_t blo = a.next64(), bhi = a.next64();
        const __int128 x = (static_cast<__int128>(ahi) << 64) | alo;
        const __int128 y = (static_cast<__int128>(bhi) << 64) | blo;
        if (!y) {
            if (err) *err = "guest divided a 128-bit value by zero";
            return false;
        }
        const __int128 q = sym == "___divti3" ? x / y
                                              : static_cast<__int128>(
                                                    static_cast<unsigned __int128>(x) /
                                                    static_cast<unsigned __int128>(y));
        ret64(cpu, static_cast<uint64_t>(q));
        cpu.r[2] = static_cast<uint32_t>(static_cast<uint64_t>(q >> 64));
        cpu.r[3] = static_cast<uint32_t>(static_cast<uint64_t>(q >> 64) >> 32);
        return true;
    }
    }  // and on into case 164

    // libc++'s shared_ptr control block, which libswiftCore uses and does not
    // define.
    //
    //   vptr (4)  shared owners (4)  weak owners (4)
    //
    // Both counts start at zero meaning "one owner", so a release that takes
    // one to -1 is the last. The two hooks that run then are the guest's own
    // virtuals, so they are called back into rather than guessed at:
    // __on_zero_shared in slot 2, after the two destructors, and
    // __on_zero_shared_weak in slot 4, after __get_deleter. A guest's own
    // control-block table says so -- slot 3 is the bind naming __get_deleter
    // and slot 4 is the app's own function -- and calling slot 3 as the weak
    // hook had been asking __get_deleter a question with no type_info and never
    // freeing a single control block.
    case 164: {
    if (sym.compare(0, 24, "__ZNSt3__119__shared_wea") == 0 ||
        sym.compare(0, 24, "__ZNKSt3__119__shared_we") == 0) {
        auto virt = [&](uint32_t self, uint32_t slot) -> bool {
            const uint32_t vptr = memory.read<uint32_t>(self);
            if (!vptr || memory.regionEnd(vptr) < static_cast<uint64_t>(vptr) + slot * 4 + 4)
                return true;  // nothing to run, and nothing to fault on
            const uint32_t fn = memory.read<uint32_t>(vptr + slot * 4);
            if (!fn) return true;
            uint64_t out = 0;
            std::string why;
            if (!objc.callGuestPointer(fn, {self}, {}, &out, &why)) {
                if (err) *err = "shared_ptr's own hook: " + why;
                return false;
            }
            return true;
        };
        if (sym == "__ZNSt3__119__shared_weak_count12__add_sharedEv") {
            const uint32_t self = a.next();
            memory.write<uint32_t>(self + 4, memory.read<uint32_t>(self + 4) + 1);
            return true;
        }
        if (sym == "__ZNSt3__119__shared_weak_count10__add_weakEv") {
            const uint32_t self = a.next();
            memory.write<uint32_t>(self + 8, memory.read<uint32_t>(self + 8) + 1);
            return true;
        }
        if (sym == "__ZNSt3__119__shared_weak_count16__release_sharedEv") {
            const uint32_t self = a.next();
            const int32_t left =
                static_cast<int32_t>(memory.read<uint32_t>(self + 4)) - 1;
            memory.write<uint32_t>(self + 4, static_cast<uint32_t>(left));
            if (left == -1) {
                if (!virt(self, 2)) return false;   // __on_zero_shared
                const int32_t w =
                    static_cast<int32_t>(memory.read<uint32_t>(self + 8)) - 1;
                memory.write<uint32_t>(self + 8, static_cast<uint32_t>(w));
                if (w == -1 && !virt(self, 4)) return false;  // ...shared_weak
                ret32(cpu, 1);
            } else {
                ret32(cpu, 0);
            }
            return true;
        }
        if (sym == "__ZNSt3__119__shared_weak_count14__release_weakEv") {
            const uint32_t self = a.next();
            const int32_t left =
                static_cast<int32_t>(memory.read<uint32_t>(self + 8)) - 1;
            memory.write<uint32_t>(self + 8, static_cast<uint32_t>(left));
            if (left == -1 && !virt(self, 4)) return false;
            return true;
        }
        if (sym == "__ZNSt3__119__shared_weak_countD2Ev" ||
            sym == "__ZNSt3__119__shared_weak_countD1Ev") {
            a.next();
            return true;  // the counts are the whole of it
        }
        // __get_deleter, which answers "no deleter of that type". A guest that
        // asked has a type_info this side cannot compare against anything.
        if (sym == "__ZNKSt3__119__shared_weak_count13__get_deleterERKSt9type_info") {
            ret32(cpu, 0);
            return true;
        }
        // lock(), which is how a weak_ptr becomes a shared one: take another
        // shared owner unless the object is already gone. -1 is "gone", for
        // the same reason it is above -- zero means one owner throughout.
        if (sym == "__ZNSt3__119__shared_weak_count4lockEv") {
            const uint32_t self = a.next();
            const int32_t owners = static_cast<int32_t>(memory.read<uint32_t>(self + 4));
            if (owners == -1) {
                ret32(cpu, 0);
            } else {
                memory.write<uint32_t>(self + 4, static_cast<uint32_t>(owners + 1));
                ret32(cpu, self);
            }
            return true;
        }
    }
    // __shared_count, which is the same object without the weak half: a vptr
    // and one owner count. shared_ptr's control block derives from the pair
    // above, but a shared_ptr with no weak_ptr ever taken of it -- which is
    // most of a guest's -- releases through this one.
    if (sym == "__ZNSt3__114__shared_count16__release_sharedEv" ||
        sym == "__ZNSt3__114__shared_countD2Ev" ||
        sym == "__ZNSt3__114__shared_countD1Ev") {
        const uint32_t self = a.next();
        if (sym != "__ZNSt3__114__shared_count16__release_sharedEv") return true;
        const int32_t left =
            static_cast<int32_t>(memory.read<uint32_t>(self + 4)) - 1;
        memory.write<uint32_t>(self + 4, static_cast<uint32_t>(left));
        if (left == -1) {
            // __on_zero_shared, the guest's own third slot. The same reading
            // as the pair above: two destructors and then the hook.
            const uint32_t vptr = memory.read<uint32_t>(self);
            const uint32_t fn =
                vptr && memory.regionEnd(vptr) >= static_cast<uint64_t>(vptr) + 12
                    ? memory.read<uint32_t>(vptr + 8)
                    : 0;
            if (fn) {
                uint64_t out = 0;
                std::string why;
                if (!objc.callGuestPointer(fn, {self}, {}, &out, &why)) {
                    if (err) *err = "shared_ptr's own hook: " + why;
                    return false;
                }
            }
        }
        ret32(cpu, left == -1 ? 1 : 0);
        return true;
    }
    // The mutex a shared_ptr's atomic_* free functions take, which libc++
    // hands out of a fixed table of sixteen chosen by hashing the pointer.
    //
    // One address for every pointer: a cell of the guest heap's that nothing
    // else is kept in, the same each time, so that a guest holding one from
    // an earlier call is holding the same thing. Its lock() and unlock() are
    // the guest mutex keyed by that address -- names in the ObjC bridge's
    // kCxxSync, answered before this bridge is asked -- so one guest thread
    // inside an atomic_load waits for another inside an atomic_store. One
    // mutex where libc++ has sixteen excludes more than it needs to and never
    // less, and the guest mutex nests, so a thread that takes it twice is not
    // stopped by itself.
    if (sym == "__ZNSt3__112__get_sp_mutEPKv") {
        if (!sp_mut_) {
            sp_mut_ = heap_.alloc(8);
            if (sp_mut_) memset(memory.host(sp_mut_), 0, 8);
        }
        ret32(cpu, sp_mut_);
        return true;
    }
    }  // and on into case 165
    // libc++'s hash table growth, which its unordered containers ask for.
    case 165: {
    if (sym == "__ZNSt3__112__next_primeEm") {
        uint32_t n = a.next();
        auto prime = [](uint32_t v) {
            if (v < 2) return 2u;
            for (;; ++v) {
                bool ok = true;
                for (uint32_t d = 2; d * d <= v && ok; ++d) ok = v % d != 0;
                if (ok) return v;
            }
        };
        ret32(cpu, prime(n));
        return true;
    }
    }  // and on into case 166

    // libc++'s std::string, which is a different object from the libstdc++ one
    // modelled further down: that one is a single pointer to characters with a
    // header in front, and this one is twelve bytes carried by value.
    //
    //   long:  cap|1 (4)  size (4)  data (4)
    //   short: size<<1 (1)  chars (11)
    //
    // The low bit of the first byte says which, and the guest's own inlined
    // copies read it that way -- so the layout is not a choice here any more
    // than the unwinder's frame was.
    //
    // This is libc++ as it was before the fields were reordered in 2022, which
    // put the data pointer first and moved the flag to the top bit of the last
    // byte. Every guest here predates that by years; the SDK's own headers do
    // not, so they are not the reference for this.
    // Both manglings. A const member is `__ZNK`, not `__ZN`, and matching
    // only the second silently hid every const entry written below --
    // `compare(const char*)` was implemented and unreachable, and the app
    // that called it was told there was no bridge for it.
    case 166: {
    if (sym.compare(0, 20, "__ZNSt3__112basic_st") == 0 ||
        sym.compare(0, 21, "__ZNKSt3__112basic_st") == 0) {
        // Ten, not eleven. `__short` is one size byte and `__data_[__min_cap]`
        // with `__min_cap = (sizeof(__long) - 1)/sizeof(char)` = 11 on a
        // 32-bit build, so the buffer is eleven bytes -- and the terminator
        // lives in it. libc++ says so itself: capacity() answers
        // `__min_cap - 1`, and an eleventh character promotes the string to
        // the long form.
        //
        // At eleven this kept the string short and setSize then wrote the NUL
        // at p+1+11, which is the *thirteenth* byte of a twelve-byte object --
        // one byte past its end, every time, on the field that follows it.
        //
        // It showed as pointers ending in 00: a struct that keeps a pointer
        // beside its string had the pointer's low byte cleared by an
        // eleven-character name.
        constexpr uint32_t kShortCap = 10;
        // Every entry reads the string object it is handed, and a guest that
        // hands a null one -- or the far end of a pointer it has lost -- made
        // that read here, outside the guest, where it ended the launcher:
        // a copy constructor was given a null source, and SIGBUS took every app
        // down with it. On a phone the same read is the app's own fault, so it
        // is made one here: the object `this` names, and the source when the
        // first parameter is `const basic_string&` (ERKS5_), must be twelve
        // bytes of guest memory.
        {
            auto whole = [&](uint32_t p) {
                return p >= 0x1000 && memory.isMapped(p) &&
                       memory.regionEnd(p) >= static_cast<uint64_t>(p) + 12;
            };
            const bool takes_string = sym.find("ERKS5_") != std::string::npos;
            const uint32_t bad = !whole(cpu.r[0]) ? cpu.r[0]
                                 : (takes_string && !whole(cpu.r[1])) ? cpu.r[1]
                                                                       : 1u;
            if (bad != 1u) {
                if (err) {
                    char why[96];
                    snprintf(why, sizeof why, "std::string at %#x is not guest memory", bad);
                    *err = std::string(sym) + ": " + why;
                }
                return false;
            }
        }
        auto isLong = [&](uint32_t p) { return (memory.read<uint8_t>(p) & 1) != 0; };
        auto sizeOf = [&](uint32_t p) -> uint32_t {
            return isLong(p) ? memory.read<uint32_t>(p + 4)
                             : (memory.read<uint8_t>(p) >> 1);
        };
        auto dataOf = [&](uint32_t p) -> uint32_t {
            return isLong(p) ? memory.read<uint32_t>(p + 8) : p + 1;
        };
        auto capOf = [&](uint32_t p) -> uint32_t {
            return isLong(p) ? (memory.read<uint32_t>(p) & ~1u) - 1 : kShortCap;
        };
        // Grows to hold `want` characters, keeping what is there. Short stays
        // short while it fits, because the guest's inlined reads depend on it.
        //
        // By doubling, the way libc++ itself grows, and not to the size asked
        // for: a string built a character at a time otherwise copies all of
        // itself on every character, and a guest that reads its data files that
        // way as it launches is minutes of the launcher copying bytes, with the
        // guest at a standstill.
        auto reserve = [&](uint32_t p, uint32_t want) -> bool {
            const uint32_t had = capOf(p);
            if (want <= had) return true;
            const uint32_t n = sizeOf(p);
            const uint64_t doubled = 2ull * had;
            const uint64_t room = want > doubled ? want : doubled;
            if (room > (1ull << 30)) return false;
            const uint32_t cap = static_cast<uint32_t>((room + 16) & ~uint64_t(15));
            const uint32_t block = heap_.alloc(cap + 1);
            if (!block) return false;
            const uint32_t old = dataOf(p);
            memory.writeBytes(block, memory.host(old), (n < cap ? n : cap) + 1);
            if (isLong(p)) heap_.free(old);
            memory.write<uint32_t>(p, (cap + 1) | 1u);
            memory.write<uint32_t>(p + 4, n);
            memory.write<uint32_t>(p + 8, block);
            return true;
        };
        auto setSize = [&](uint32_t p, uint32_t n) {
            if (isLong(p)) memory.write<uint32_t>(p + 4, n);
            else memory.write<uint8_t>(p, static_cast<uint8_t>(n << 1));
            memory.write<uint8_t>(dataOf(p) + n, 0);
        };
        auto appendBytes = [&](uint32_t p, uint32_t from, uint32_t n) -> bool {
            const uint32_t was = sizeOf(p);
            // Read before the reserve, which may move the string -- and
            // `from` may be inside it, appending a string to itself.
            const std::string bytes =
                n ? std::string(reinterpret_cast<const char*>(memory.host(from)), n) : std::string();
            if (!reserve(p, was + n)) return false;
            if (n) memory.writeBytes(dataOf(p) + was, bytes.data(), n);
            setSize(p, was + n);
            return true;
        };
        auto cstrLen = [&](uint32_t p) -> uint32_t {
            uint32_t n = 0;
            while (p && memory.read<uint8_t>(p + n)) {
                if (++n > (1u << 24)) break;
            }
            return n;
        };

        // __init(const char*, size_t) and the two-argument constructor built
        // on it: the object is raw when it arrives.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6__initEPKcm") {
            const uint32_t self = a.next(), from = a.next(), n = a.next();
            memory.write<uint8_t>(self, 0);
            memory.write<uint8_t>(self + 1, 0);
            if (!reserve(self, n)) {
                if (err) *err = "no room in the guest heap for a std::string";
                return false;
            }
            const uint32_t dst = dataOf(self);
            for (uint32_t i = 0; i < n; ++i)
                memory.write<uint8_t>(dst + i, memory.read<uint8_t>(from + i));
            setSize(self, n);
            ret32(cpu, self);
            return true;
        }
        // The copy constructor.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEC1ERKS5_" ||
            sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEC2ERKS5_") {
            const uint32_t self = a.next(), other = a.next();
            const uint32_t n = sizeOf(other), from = dataOf(other);
            memory.write<uint8_t>(self, 0);
            memory.write<uint8_t>(self + 1, 0);
            if (!reserve(self, n)) {
                if (err) *err = "no room in the guest heap for a std::string";
                return false;
            }
            const uint32_t dst = dataOf(self);
            for (uint32_t i = 0; i < n; ++i)
                memory.write<uint8_t>(dst + i, memory.read<uint8_t>(from + i));
            setSize(self, n);
            ret32(cpu, self);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEED1Ev" ||
            sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEED2Ev") {
            const uint32_t self = a.next();
            if (isLong(self)) heap_.free(memory.read<uint32_t>(self + 8));
            memory.write<uint8_t>(self, 0);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6appendEPKc") {
            const uint32_t self = a.next(), from = a.next();
            if (!appendBytes(self, from, cstrLen(from))) {
                if (err) *err = "no room in the guest heap for a std::string";
                return false;
            }
            ret32(cpu, self);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6appendEPKcm") {
            const uint32_t self = a.next(), from = a.next(), n = a.next();
            if (!appendBytes(self, from, n)) {
                if (err) *err = "no room in the guest heap for a std::string";
                return false;
            }
            ret32(cpu, self);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE9push_backEc") {
            const uint32_t self = a.next();
            const uint8_t c = static_cast<uint8_t>(a.next());
            const uint32_t was = sizeOf(self);
            if (!reserve(self, was + 1)) {
                if (err) *err = "no room in the guest heap for a std::string";
                return false;
            }
            memory.write<uint8_t>(dataOf(self) + was, c);
            setSize(self, was + 1);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE7reserveEm") {
            const uint32_t self = a.next(), want = a.next();
            if (!reserve(self, want)) {
                if (err) *err = "no room in the guest heap for a std::string";
                return false;
            }
            return true;
        }
        // A run of guest bytes taken out whole before anything here grows the
        // string. assign and replace are both allowed to be handed a pointer
        // into the very buffer they are about to reallocate -- `s = s.c_str()`
        // is legal and does happen -- and reading through the move would read
        // freed memory.
        auto bytesOf = [&](uint32_t from, uint32_t n) {
            return n ? std::string(reinterpret_cast<const char*>(memory.host(from)), n)
                     : std::string();
        };
        auto wholeOf = [&](uint32_t p) { return bytesOf(dataOf(p), sizeOf(p)); };
        auto writeAll = [&](uint32_t p, const std::string& s) -> bool {
            if (!reserve(p, static_cast<uint32_t>(s.size()))) return false;
            if (!s.empty()) memory.writeBytes(dataOf(p), s.data(), s.size());
            setSize(p, static_cast<uint32_t>(s.size()));
            return true;
        };
        // A raw object becomes an empty short string. Both bytes matter: the
        // first is the size-and-flag and the second is the NUL a guest's own
        // inlined c_str() will read.
        auto initRaw = [&](uint32_t p) {
            memory.write<uint8_t>(p, 0);
            memory.write<uint8_t>(p + 1, 0);
        };
        auto noRoom = [&]() -> bool {
            if (err) *err = "no room in the guest heap for a std::string";
            return false;
        };
        constexpr uint32_t kNpos = 0xffffffffu;

        // __init(const char*, size_t, size_t): the third argument is how much
        // to reserve, which is a hint and not the length.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6__initEPKcmm") {
            const uint32_t self = a.next(), from = a.next();
            const uint32_t n = a.next(), want = a.next();
            const std::string s = bytesOf(from, n);
            initRaw(self);
            if (!reserve(self, want > n ? want : n)) return noRoom();
            if (!writeAll(self, s)) return noRoom();
            ret32(cpu, self);
            return true;
        }
        // __init(size_t, char): n copies of one character.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6__initEmc") {
            const uint32_t self = a.next(), n = a.next();
            const char c = static_cast<char>(a.next());
            initRaw(self);
            if (!writeAll(self, std::string(n, c))) return noRoom();
            ret32(cpu, self);
            return true;
        }
        const bool counted = sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6assignEPKcm";
        if (counted || sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6assignEPKc") {
            const uint32_t self = a.next(), from = a.next();
            const uint32_t n = counted ? a.next() : cstrLen(from);
            if (!writeAll(self, bytesOf(from, n))) return noRoom();
            ret32(cpu, self);
            return true;
        }
        // operator=(const basic_string&). Self-assignment has to leave the
        // string alone rather than empty it, which is what writing the size
        // back first would do.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEaSERKS5_") {
            const uint32_t self = a.next(), other = a.next();
            if (self != other && !writeAll(self, wholeOf(other))) return noRoom();
            ret32(cpu, self);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEaSEc") {
            const uint32_t self = a.next();
            const char c = static_cast<char>(a.next());
            if (!writeAll(self, std::string(1, c))) return noRoom();
            ret32(cpu, self);
            return true;
        }
        // resize(n, c): shorter truncates, longer pads with c. In place, and
        // touching only what changes -- see reserve for what a copy of the
        // whole string per call costs a string grown one character at a time.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6resizeEmc") {
            const uint32_t self = a.next(), n = a.next();
            const char c = static_cast<char>(a.next());
            const uint32_t was = sizeOf(self);
            if (n > was) {
                if (!reserve(self, n)) return noRoom();
                memset(memory.host(dataOf(self) + was), static_cast<unsigned char>(c), n - was);
            }
            setSize(self, n);
            return true;
        }
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6insertEmPKc") {
            const uint32_t self = a.next(), pos = a.next(), from = a.next();
            std::string s = wholeOf(self);
            if (pos > s.size()) {
                if (err) *err = "std::string insert past the end";
                return false;
            }
            s.insert(pos, bytesOf(from, cstrLen(from)));
            if (!writeAll(self, s)) return noRoom();
            ret32(cpu, self);
            return true;
        }
        // replace(pos, n1, const char*): n1 may run past the end, which means
        // to the end, and is not an error.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE7replaceEmmPKc") {
            const uint32_t self = a.next(), pos = a.next();
            const uint32_t n1 = a.next(), from = a.next();
            std::string s = wholeOf(self);
            if (pos > s.size()) {
                if (err) *err = "std::string replace past the end";
                return false;
            }
            s.replace(pos, n1, bytesOf(from, cstrLen(from)));
            if (!writeAll(self, s)) return noRoom();
            ret32(cpu, self);
            return true;
        }
        // basic_string(const basic_string&, pos, n, const allocator&): the
        // allocator is an empty class and still occupies an argument word.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEC1ERKS5_mmRKS4_" ||
            sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEC2ERKS5_mmRKS4_") {
            const uint32_t self = a.next(), other = a.next();
            const uint32_t pos = a.next(), n = a.next();
            const std::string s = wholeOf(other);
            if (pos > s.size()) {
                if (err) *err = "std::string substring starts past the end";
                return false;
            }
            initRaw(self);
            if (!writeAll(self, s.substr(pos, n))) return noRoom();
            ret32(cpu, self);
            return true;
        }
        // at(pos) hands back a reference, which is the address of the
        // character. Out of range is a throw in libc++ and a hard stop here:
        // the alternative is answering with an address the guest will write
        // through.
        if (sym == "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE2atEm" ||
            sym == "__ZNKSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE2atEm") {
            const uint32_t self = a.next(), pos = a.next();
            if (pos >= sizeOf(self)) {
                if (err) *err = "std::string::at past the end";
                return false;
            }
            ret32(cpu, dataOf(self) + pos);
            return true;
        }
        if (sym == "__ZNKSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE4findEcm") {
            const uint32_t self = a.next();
            const uint8_t c = static_cast<uint8_t>(a.next());
            const uint32_t pos = a.next(), n = sizeOf(self), p = dataOf(self);
            uint32_t found = kNpos;
            for (uint32_t i = pos; i < n && found == kNpos; ++i)
                if (memory.read<uint8_t>(p + i) == c) found = i;
            ret32(cpu, found);
            return true;
        }
        if (sym == "__ZNKSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE7compareEPKc") {
            const uint32_t self = a.next(), other = a.next();
            const uint32_t n = sizeOf(self), m = cstrLen(other);
            const uint32_t p = dataOf(self);
            int r = 0;
            for (uint32_t i = 0; i < n && i < m && !r; ++i) {
                r = static_cast<int>(memory.read<uint8_t>(p + i)) -
                    static_cast<int>(memory.read<uint8_t>(other + i));
            }
            if (!r) r = n < m ? -1 : (n > m ? 1 : 0);
            ret32(cpu, static_cast<uint32_t>(r));
            return true;
        }
        // Every other method of the char string, and every method of the
        // wchar_t one, by the generic reading in libcxxStringMethod. After
        // the ones spelled out above, so that those keep answering.
        {
            static const char kChar[] =
                "__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE";
            static const char kWide[] =
                "__ZNSt3__112basic_stringIwNS_11char_traitsIwEENS_9allocatorIwEEE";
            const bool konst = sym.compare(0, 5, "__ZNK") == 0;
            const std::string plain = konst ? "__ZN" + sym.str().substr(5) : sym.str();
            const size_t head = sizeof kChar - 1;
            std::string why;
            bool done = false, known = false;
            if (plain.compare(0, head, kChar) == 0) {
                known = true;
                done = libcxxStringMethod<uint8_t>(plain.substr(head), konst, a, cpu, memory, heap_, &why);
            } else if (plain.compare(0, head, kWide) == 0) {
                known = true;
                done = libcxxStringMethod<uint32_t>(plain.substr(head), konst, a, cpu, memory, heap_, &why);
            }
            if (done) return true;
            if (known && !why.empty()) {
                if (err) *err = why;
                return false;
            }
        }
    }
    }  // and on into case 167
    // libc++'s length_error, which a string throws when asked for more than it
    // can hold. Nothing here can hold that much either. The string's own and
    // the vector's are separate symbols and both arrive: a string that has
    // been asked to grow past max_size() calls the first, and an app may import
    // it without the second.
    case 167: {
    if (sym == "__ZNKSt3__120__vector_base_commonILb1EE20__throw_length_errorEv" ||
        sym == "__ZNKSt3__121__basic_string_commonILb1EE20__throw_length_errorEv") {
        if (err) *err = "guest asked a container for more than it can hold";
        return false;
    }
    }  // and on into case 168

    // libc++'s std::sort over a run of guest words, which is what Swift's
    // runtime reaches for.
    //
    // The template is instantiated in libswiftCore and *not* defined there:
    // the library imports it, so the copy that would have come from
    // libc++.dylib is this side's to provide. The comparator argument is a
    // `__less` -- an empty struct with an operator() that is `a < b` and
    // nothing else -- so it carries no state and there is nothing to call
    // back into the guest for.
    //
    // `m` in the mangling is `unsigned long`: eight bytes where this is
    // compiled and four in the guest, which is the whole reason it cannot
    // simply be forwarded.
    case 168: {
    // The same sort over the other element types, by the one letter the
    // mangling names them with: the size, and how two of them compare.
    static const std::string kSortHead = "__ZNSt3__16__sortIRNS_6__lessI";
    const std::string& sort_name = sym.str();
    const size_t sh = kSortHead.size();
    const bool sort_of_one_type =
        sort_name.size() == sh + 17 && sort_name.compare(0, sh, kSortHead) == 0 &&
        sort_name[sh + 1] == sort_name[sh] && sort_name.compare(sh + 2, 3, "EEP") == 0 &&
        sort_name[sh + 5] == sort_name[sh] && sort_name.compare(sh + 6, 11, "EEvT0_S5_T_") == 0 &&
        sort_name[sh] != 'm' && sort_name[sh] != 'j';
    if (sort_of_one_type) {
        const char t = sort_name[sh];
        const uint32_t first = a.next(), last = a.next();
        uint32_t size = 0;
        switch (t) {
            case 'c': case 'a': case 'h': case 'b': size = 1; break;
            case 's': case 't': size = 2; break;
            case 'i': case 'l': case 'f': size = 4; break;
            case 'x': case 'y': case 'd': case 'e': size = 8; break;
            default: break;
        }
        if (!size || last < first || (last - first) % size) {
            if (err) *err = "std::sort over a range or a type this does not know";
            return false;
        }
        const uint32_t n = (last - first) / size;
        if (n > 1 && memory.regionEnd(first) < static_cast<uint64_t>(first) + n * size) {
            if (err) *err = "std::sort was given a range that runs off the end of what the guest has";
            return false;
        }
        auto sortAs = [&](auto zero) {
            using V = decltype(zero);
            std::vector<V> v(n);
            for (uint32_t i = 0; i < n; ++i) v[i] = memory.read<V>(first + i * size);
            std::sort(v.begin(), v.end());
            for (uint32_t i = 0; i < n; ++i) memory.write<V>(first + i * size, v[i]);
        };
        switch (t) {
            case 'c': case 'a': sortAs(int8_t{}); break;
            case 'h': case 'b': sortAs(uint8_t{}); break;
            case 's': sortAs(int16_t{}); break;
            case 't': sortAs(uint16_t{}); break;
            case 'i': case 'l': sortAs(int32_t{}); break;
            case 'f': sortAs(float{}); break;
            case 'x': sortAs(int64_t{}); break;
            case 'y': sortAs(uint64_t{}); break;
            case 'd': case 'e': sortAs(double{}); break;
        }
        return true;
    }
    if (sym == "__ZNSt3__16__sortIRNS_6__lessImmEEPmEEvT0_S5_T_" ||
        sym == "__ZNSt3__16__sortIRNS_6__lessIjjEEPjEEvT0_S5_T_") {
        const uint32_t first = a.next(), last = a.next();
        if (last < first || (last - first) % 4) {
            if (err) *err = "std::sort was given a range that is not one";
            return false;
        }
        const uint32_t n = (last - first) / 4;
        if (n > 1) {
            if (memory.regionEnd(first) < static_cast<uint64_t>(first) + n * 4) {
                if (err) *err = "std::sort was given a range that runs off the "
                                "end of what the guest has";
                return false;
            }
            std::vector<uint32_t> v(n);
            for (uint32_t i = 0; i < n; ++i) v[i] = memory.read<uint32_t>(first + i * 4);
            std::sort(v.begin(), v.end());
            for (uint32_t i = 0; i < n; ++i) memory.write<uint32_t>(first + i * 4, v[i]);
        }
        return true;
    }
    }  // and on into case 169

    // std::string, as GCC's libstdc++ laid it out before C++11: the object is
    // one pointer, and what it points at is the characters, with a header
    // sitting immediately in front of them --
    //
    //     length (4)  capacity (4)  refcount (4)  chars... NUL
    //
    // Getting that layout right is what matters, because most of std::string
    // is templates and the guest carries its own inlined copies: code already
    // compiled into the binary reads the length out of that header directly,
    // and only the handful of out-of-line entry points reach here. Refcount
    // zero means one owner, which is libstdc++'s own convention and not an
    // off-by-one.
    //
    // Reading one back means reading the header rather than looking for a NUL:
    // a std::string is allowed to contain one, and taking its length from the
    // characters instead would answer a different question than the guest's own
    // inlined code does.
    case 169: {
    // The word a std::string object holds -- its data pointer -- or 0 where the
    // object is not in mapped memory at all. A guest that reads a string member
    // of a null object passes the null page's poison word plus the member's
    // offset, 0xdead00xx, which is reserved and unmapped: read straight, the
    // fault was the launcher's (a getter copying such a member at the stop),
    // where on a device it was the guest's. Each caller below treats 0 as a
    // representation that is not mapped and fails the call instead.
    auto wordAt = [&](uint32_t at) -> uint32_t {
        return at && memory.regionEnd(at) >= static_cast<uint64_t>(at) + 4 ? memory.read<uint32_t>(at)
                                                                         : 0;
    };
    auto sread = [&](uint32_t self, uint32_t* len) -> uint32_t {
        uint32_t data = wordAt(self);
        if (data < 12 || memory.regionEnd(data - 12) < data) return 0;
        uint32_t n = memory.read<uint32_t>(data - 12);
        if (memory.regionEnd(data) < static_cast<uint64_t>(data) + n) return 0;
        *len = n;
        return data;
    };
    // The whole of a string, as host bytes. Every entry point below that
    // changes one reads it out, works on it here and writes it back: the
    // alternative is transcribing libstdc++'s in-place edits against a layout
    // the guest half also writes, and the difference between the two is
    // nothing the guest can see, because it reaches its own characters only
    // through the header this leaves behind.
    auto stext = [&](uint32_t self) -> std::string {
        uint32_t len = 0;
        uint32_t data = sread(self, &len);
        if (!data) return {};
        return std::string(reinterpret_cast<const char*>(memory.host(data)), len);
    };
    // Giving a string new contents, and with them a representation of its own.
    // Capacity is what was really allocated and never a hopeful number: the
    // guest's inlined half decides whether it may write in place by reading
    // this word, so a capacity larger than the block is an invitation to
    // overrun it. Growth doubles, as libstdc++'s _S_create does, or a loop of
    // appends reallocates on every character.
    auto swrite = [&](uint32_t self, const std::string& text) -> bool {
        uint32_t len = static_cast<uint32_t>(text.size());
        uint32_t data = wordAt(self);
        uint32_t rep = data >= 12 && memory.regionEnd(data - 12) >= data ? data - 12 : 0;
        uint32_t cap = rep ? memory.read<uint32_t>(rep + 4) : 0;
        int32_t refs = rep ? static_cast<int32_t>(memory.read<uint32_t>(rep + 8)) : 1;
        // A capacity larger than the memory behind it is not a capacity; the
        // reallocating path below is the safe answer to a header that has been
        // written over.
        if (memory.regionEnd(data) < static_cast<uint64_t>(data) + cap + 1) cap = 0;
        // A refcount below zero is libstdc++'s leaked mark, and it means the
        // same thing zero does: exactly one owner. Reallocating for it instead
        // moves the characters out from under the pointer that was leaked to
        // the guest -- which is the whole reason it was marked.
        //
        // Unity's ToLower is what that cost. It copies a string, leaks it with
        // _M_leak_hard, takes begin() once, and then calls end() on every turn
        // of the loop; each end() came through here, reallocated, and freed the
        // block the iterator was walking. The iterator is never refreshed, so
        // end() could never equal it: one ToLower of one path wrote
        // ToLower(byte) through megabytes of guest heap.
        //
        // Not reproducible run to run, because whether it dies fast or grinds
        // depends on where the allocator puts the two alternating blocks.
        //
        // The in-place branch never touches rep + 8, so the leaked mark
        // survives -- which it must.
        if (rep && refs <= 0 && len <= cap) {
            memory.write<uint32_t>(rep, len);
            memory.writeBytes(data, text.data(), len);
            memory.write<uint8_t>(data + len, 0);
            return true;
        }
        uint32_t want = len;
        if (want > cap && want < 2 * cap) want = 2 * cap;
        uint32_t grown = heap_.alloc(12 + want + 1);
        if (!grown) {
            if (err) *err = "out of guest heap growing a std::string";
            return false;
        }
        memory.write<uint32_t>(grown, len);
        memory.write<uint32_t>(grown + 4, want);
        memory.write<uint32_t>(grown + 8, 0);
        memory.writeBytes(grown + 12, text.data(), len);
        memory.write<uint8_t>(grown + 12 + len, 0);
        if (rep) {
            if (refs > 0) memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
            else heap_.free(rep);
        }
        memory.write<uint32_t>(self, grown + 12);
        return true;
    };
    // A count that came from the guest, against what is really there. npos is
    // spelled as the largest size_type and means "the rest", which is the same
    // answer any count too large gets.
    auto sclamp = [](uint32_t n, size_t from, size_t total) -> size_t {
        return n > total - from ? total - from : n;
    };
    // Read with a far longer leash than the rest of this file gives a guest
    // pointer, because what comes through here is whole documents rather than
    // names: a shader source handed over as characters is several kilobytes,
    // and the ordinary bound would build a string that stops mid-declaration.
    if (sym == "__ZNSsC1EPKcRKSaIcE" || sym == "__ZNSsC1EPKc") {
        uint32_t self = a.next(), src = a.next();
        std::string text = guestText(memory, src, 1u << 20);
        uint32_t len = static_cast<uint32_t>(text.size());
        uint32_t rep = heap_.alloc(12 + len + 1);
        if (!rep) {
            if (err) *err = "out of guest heap building a std::string";
            return false;
        }
        memory.write<uint32_t>(rep, len);
        memory.write<uint32_t>(rep + 4, len);
        memory.write<uint32_t>(rep + 8, 0);
        memory.writeBytes(rep + 12, text.data(), len);
        memory.write<uint8_t>(rep + 12 + len, 0);
        memory.write<uint32_t>(self, rep + 12);
        ret32(cpu, self);
        return true;
    }
    // Copying one shares the characters and counts the new owner, which is the
    // whole point of the layout above: libstdc++ only ever copies the bytes
    // when the source has been handed out for writing, and it marks that by
    // driving the refcount negative. Cloning here regardless would be correct
    // in isolation and wrong in company -- the guest's own inlined copies
    // decrement the same word, and a count that was never raised reaches zero
    // one owner early.
    if (sym == "__ZNSsC1ERKSs" || sym == "__ZNSsC2ERKSs") {
        uint32_t self = a.next(), other = a.next();
        uint32_t data = wordAt(other);
        uint32_t rep = data >= 12 ? data - 12 : 0;
        if (!rep || memory.regionEnd(rep) < rep + 12) {
            if (err) *err = "std::string copied from a representation that is not mapped";
            return false;
        }
        int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
        if (refs >= 0) {
            memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs + 1));
            memory.write<uint32_t>(self, data);
        } else {
            uint32_t len = memory.read<uint32_t>(rep);
            if (memory.regionEnd(data) < static_cast<uint64_t>(data) + len + 1) {
                if (err) *err = "std::string is longer than the memory holding it";
                return false;
            }
            uint32_t copy = heap_.alloc(12 + len + 1);
            if (!copy) {
                if (err) *err = "out of guest heap copying a std::string";
                return false;
            }
            memory.write<uint32_t>(copy, len);
            memory.write<uint32_t>(copy + 4, len);
            memory.write<uint32_t>(copy + 8, 0);
            uint8_t* from = memory.host(data);
            memory.writeBytes(copy + 12, from, len);
            memory.write<uint8_t>(copy + 12 + len, 0);
            memory.write<uint32_t>(self, copy + 12);
        }
        ret32(cpu, self);
        return true;
    }
    // Growing the buffer without changing what is in it. A string that is
    // shared has to be cloned even when it is already big enough, because the
    // caller is asking for room it intends to write into and the other owners
    // are not expecting that.
    if (sym == "__ZNSs7reserveEm") {
        uint32_t self = a.next(), want = a.next();
        uint32_t data = wordAt(self);
        uint32_t rep = data >= 12 ? data - 12 : 0;
        if (!rep || memory.regionEnd(rep) < rep + 12) {
            if (err) *err = "std::string::reserve on a representation that is not mapped";
            return false;
        }
        uint32_t len = memory.read<uint32_t>(rep);
        uint32_t cap = memory.read<uint32_t>(rep + 4);
        int32_t refs = static_cast<int32_t>(memory.read<uint32_t>(rep + 8));
        if (want == cap && refs == 0) return true;
        if (want < len) want = len;
        if (memory.regionEnd(data) < static_cast<uint64_t>(data) + len + 1) {
            if (err) *err = "std::string is longer than the memory holding it";
            return false;
        }
        uint32_t grown = heap_.alloc(12 + want + 1);
        if (!grown) {
            if (err) *err = "out of guest heap growing a std::string";
            return false;
        }
        memory.write<uint32_t>(grown, len);
        memory.write<uint32_t>(grown + 4, want);
        memory.write<uint32_t>(grown + 8, 0);
        memory.writeBytes(grown + 12, memory.host(data), len);
        memory.write<uint8_t>(grown + 12 + len, 0);
        if (refs > 0) memory.write<uint32_t>(rep + 8, static_cast<uint32_t>(refs - 1));
        else heap_.free(rep);
        memory.write<uint32_t>(self, grown + 12);
        return true;
    }
    // Ordering. Not strcmp: the comparison runs over the shorter of the two
    // lengths and only then falls back to which string is longer, so a string
    // carrying an embedded NUL orders by all of its characters rather than by
    // the ones before the first zero. What comes back is the sign, but the
    // magnitude is libstdc++'s -- the difference of the two lengths -- and the
    // guest's inlined operator< only ever looks at the sign.
