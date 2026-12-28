// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the names that came later: DNS service discovery, fts, the private frameworks' names, and the libc that came with them.
    // MB_CUR_MAX is a call on Darwin, and the C locale's answer is one.
    if (sym == "____mb_cur_max") {
        ret32(cpu, 1);
        return true;
    }
    if (sym == "_bsd_signal") {
        cpu.r[0] = a.next();
        cpu.r[1] = a.next();
        return call("_signal", interpreter, objc, err);
    }
    if (sym == "_jrand48" || sym == "_nrand48" || sym == "_lrand48") {
        // The 48-bit generators: lrand48 on the shared state, the other two
        // on the three shorts the caller keeps.
        if (sym == "_lrand48") { ret32(cpu, static_cast<uint32_t>(::lrand48())); return true; }
        const uint32_t xsubi = a.next();
        if (!range(xsubi, 6)) return bail(sym.c_str());
        unsigned short x[3];
        memcpy(x, memory.host(xsubi), 6);
        const long v = sym == "_jrand48" ? ::jrand48(x) : ::nrand48(x);
        memcpy(memory.host(xsubi), x, 6);
        ret32(cpu, static_cast<uint32_t>(v));
        return true;
    }
    if (sym == "_lldiv") {
        // A sixteen-byte answer through the caller's buffer in r0, the two
        // 64-bit operands after it in r1:r2 and r3 plus the stack.
        const uint32_t out = a.next();
        const int64_t x = static_cast<int64_t>(a.next64()), y = static_cast<int64_t>(a.next64());
        const bool wraps = y == -1 && x == INT64_MIN;
        const int64_t q = !y ? 0 : wraps ? INT64_MIN : x / y;
        const int64_t r = !y || wraps ? 0 : x % y;
        if (range(out, 16)) {
            memory.write<int64_t>(out, q);
            memory.write<int64_t>(out + 8, r);
        }
        ret32(cpu, out);
        return true;
    }
    if (sym == "_mktemp") {
        const uint32_t tmpl = a.next();
        const std::string t = gstr(tmpl);
        if (!range(tmpl, t.size() + 1)) return bail("mktemp");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        const char* got = ::mktemp(reinterpret_cast<char*>(memory.host(tmpl)));
#pragma clang diagnostic pop
        ret32(cpu, got ? tmpl : 0);
        return true;
    }
    if (sym == "_scanf" || sym == "_vscanf") {
        // From a console nobody types into: end of file before anything.
        ret32(cpu, UINT32_MAX);
        return true;
    }
    if (sym == "_sem_init" || sym == "_sem_destroy" || sym == "_semop") {
        // Unnamed POSIX semaphores are not in Darwin's libc either, and
        // System V's are not an app's: both fail as they do on a device.
        return failWith(ENOSYS, UINT32_MAX);
    }
    // And the named ones cannot be asked their count. Darwin's kernel has
    // answered sem_getvalue with ENOSYS since before there was an iPhone and
    // still does, leaving the caller's int alone, so a guest that calls it
    // has only ever run down the branch for "could not tell". The counts are
    // kept here and could be read out, and that would be an answer no device
    // gave.
    if (sym == "_sem_getvalue") return failWith(ENOSYS, UINT32_MAX);
    if (sym == "_setattrlist") {
        return failWith(ENOTSUP, UINT32_MAX);
    }
    if (sym == "_setuid") {
        const uint32_t uid = a.next();
        if (uid != 501 && uid != ::getuid()) return failWith(EPERM, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_strtoumax") {
        const uint32_t s0 = a.next(), end_at = a.next();
        const int base = static_cast<int32_t>(a.next());
        const std::string text = gstr(s0);
        char* end = nullptr;
        errno = 0;
        const uintmax_t v = ::strtoumax(text.c_str(), &end, base);
        if (errno) if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, errno);
        if (end_at && range(end_at, 4)) memory.write<uint32_t>(end_at, s0 + static_cast<uint32_t>(end - text.c_str()));
        ret64(cpu, static_cast<uint64_t>(v));
        return true;
    }
    if (sym == "_thread_abort" || sym == "_thread_policy" || sym == "_vm_purgable_control") {
        // The Mach thread calls an app makes on its own threads, agreed to;
        // and a purgeable region's state, which here is never purged.
        if (sym == "_vm_purgable_control") {
            a.next();
            a.next();
            const uint32_t control = a.next(), state = a.next();
            if (control == 1 /* VM_PURGABLE_GET_STATE */ && range(state, 4)) memory.write<uint32_t>(state, 0);
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_csops") {
        // (pid, ops, buffer, size): the code-signing status a jailbreak
        // check asks for -- valid and signed, as an App Store app's is.
        a.next();
        const uint32_t ops = a.next(), buf = a.next(), size = a.next();
        if (ops == 0 /* CS_OPS_STATUS */ && size >= 4 && range(buf, 4)) {
            memory.write<uint32_t>(buf, 0x00000001u | 0x00000200u);  // CS_VALID | CS_HARD... signed
            ret32(cpu, 0);
            return true;
        }
        return failWith(EINVAL, UINT32_MAX);
    }
    if (sym == "_wcspbrk" || sym == "_wcsstr") {
        const uint32_t s1 = a.next(), s2 = a.next();
        auto wide = [&](uint32_t at) {
            std::u32string w;
            for (uint32_t p = at; at && range(p, 4) && w.size() < (1u << 20); p += 4) {
                const uint32_t c = memory.read<uint32_t>(p);
                if (!c) break;
                w.push_back(c);
            }
            return w;
        };
        const std::u32string hay = wide(s1), needle = wide(s2);
        const size_t at = sym == "_wcsstr" ? hay.find(needle) : hay.find_first_of(needle);
        ret32(cpu, at == std::u32string::npos ? 0 : s1 + 4 * static_cast<uint32_t>(at));
        return true;
    }
    if (sym == "_wcstol" || sym == "_wcstoul" || sym == "_wcstoll" || sym == "_wcstoull") {
        const uint32_t s0 = a.next(), end_at = a.next();
        const int base = static_cast<int32_t>(a.next());
        std::string narrow;
        for (uint32_t p = s0; s0 && range(p, 4) && narrow.size() < 512; p += 4) {
            const uint32_t c = memory.read<uint32_t>(p);
            if (!c) break;
            narrow.push_back(c < 0x80 ? static_cast<char>(c) : '\x7f');
        }
        char* end = nullptr;
        errno = 0;
        // A long long is eight bytes on both sides, so the host's range is
        // the guest's, and the answer comes back in r0 and r1.
        if (sym == "_wcstoll" || sym == "_wcstoull") {
            const uint64_t v64 = sym == "_wcstoll"
                                     ? static_cast<uint64_t>(::strtoll(narrow.c_str(), &end, base))
                                     : static_cast<uint64_t>(::strtoull(narrow.c_str(), &end, base));
            if (errno == ERANGE)
                if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, ERANGE);
            if (end_at && range(end_at, 4))
                memory.write<uint32_t>(end_at, s0 + 4 * static_cast<uint32_t>(end - narrow.c_str()));
            ret64(cpu, v64);
            return true;
        }
        // A guest long is four bytes, so the range is a 32-bit one.
        const long long v = sym == "_wcstol" ? ::strtol(narrow.c_str(), &end, base) : 0;
        const unsigned long long u = sym == "_wcstoul" ? ::strtoul(narrow.c_str(), &end, base) : 0;
        uint32_t answer;
        bool out_of_range = false;
        if (sym == "_wcstol") {
            out_of_range = v > INT32_MAX || v < INT32_MIN;
            answer = v > INT32_MAX ? uint32_t(INT32_MAX) : v < INT32_MIN ? uint32_t(INT32_MIN) : static_cast<uint32_t>(v);
        } else {
            out_of_range = u > UINT32_MAX;
            answer = out_of_range ? UINT32_MAX : static_cast<uint32_t>(u);
        }
        if (out_of_range)
            if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, ERANGE);
        if (end_at && range(end_at, 4)) memory.write<uint32_t>(end_at, s0 + 4 * static_cast<uint32_t>(end - narrow.c_str()));
        ret32(cpu, answer);
        return true;
    }
    if (sym == "_wcwidth") {
        const uint32_t c = a.next();
        ret32(cpu, static_cast<uint32_t>(::wcwidth(static_cast<wchar_t>(c))));
        return true;
    }
    if (sym == "_vswprintf" || sym == "_vfwprintf") {
        // The va_list forms of the wide printfs: the format narrowed, the
        // words read from the list, the text widened back -- into a buffer,
        // or written to a stream.
        const bool to_buffer = sym == "_vswprintf";
        const uint32_t first = a.next();
        const uint32_t room = to_buffer ? a.next() : 0;
        const uint32_t wfmt = a.next(), ap = a.next();
        // Through UTF-8 both ways, as swprintf goes: a character outside
        // ASCII was narrowed to '?' on the way in and split into its bytes on
        // the way out.
        const std::string fmt = utf8OfWide(memory, wfmt, 4096);
        auto words = [&memory, cursor = ap]() mutable -> uint32_t {
            const uint32_t v = memory.regionEnd(cursor) >= cursor + 4 ? memory.read<uint32_t>(cursor) : 0;
            cursor += 4;
            return v;
        };
        GuestFormat how;
        how.wide = true;
        how.flushToZero = flushesToZero(cpu);
        const std::string text = formatGuest(memory, fmt, words, &how);
        if (to_buffer) {
            const std::vector<uint32_t> points = pointsOfUtf8(text);
            if (!room || !range(first, 4ull * room)) { ret32(cpu, UINT32_MAX); return true; }
            const size_t k = std::min<size_t>(points.size(), room - 1);
            for (size_t i = 0; i < k; ++i)
                memory.write<uint32_t>(first + 4 * static_cast<uint32_t>(i), points[i]);
            memory.write<uint32_t>(first + 4 * static_cast<uint32_t>(k), 0);
            ret32(cpu, points.size() < room ? static_cast<uint32_t>(points.size()) : UINT32_MAX);
            return true;
        }
        const uint32_t buf = heap_.alloc(static_cast<uint32_t>(text.size()) + 1);
        if (!buf) return failWith(ENOMEM, UINT32_MAX);
        memory.writeBytes(buf, text.data(), text.size());
        cpu.r[0] = buf;
        cpu.r[1] = 1;
        cpu.r[2] = static_cast<uint32_t>(text.size());
        cpu.r[3] = first;
        const bool ok = call("_fwrite", interpreter, objc, err);
        heap_.free(buf);
        if (ok) ret32(cpu, static_cast<uint32_t>(text.size()));
        return ok;
    }
    if (sym == "__NSGetMachExecuteHeader") {
        // The main executable's Mach header, where the guest's image put it.
        cpu.r[0] = 0;
        return call("__dyld_get_image_header", interpreter, objc, err);
    }
    // ---- tsearch and its kin: a binary tree in the guest's heap
    //
    // Darwin's node is the key and two links, twelve bytes, and what the
    // calls answer is a pointer to the node -- whose first word is the key,
    // which is all a caller reads. The comparison is the guest's own.
    if (sym == "_tsearch" || sym == "_tfind" || sym == "_tdelete") {
        const uint32_t key = a.next(), rootp = a.next(), compar = a.next();
        if (!rootp || !range(rootp, 4) || !compar) { ret32(cpu, 0); return true; }
        std::string why;
        auto cmp = [&](uint32_t node_key) -> int32_t {
            uint64_t rv = 0;
            if (!objc.callGuestPointer(compar, {key, node_key}, {}, &rv, &why)) return 0;
            return static_cast<int32_t>(static_cast<uint32_t>(rv));
        };
        uint32_t link = rootp, parent = 0;
        while (const uint32_t node = memory.read<uint32_t>(link)) {
            const int32_t c = cmp(memory.read<uint32_t>(node));
            if (!why.empty()) { if (err) *err = sym.str() + "'s comparator: " + why; return false; }
            if (c == 0) {
                if (sym != "_tdelete") { ret32(cpu, node); return true; }
                // Deleted: the node's place taken by its right subtree, with
                // the left subtree hung under the leftmost of that.
                const uint32_t left = memory.read<uint32_t>(node + 4), right = memory.read<uint32_t>(node + 8);
                uint32_t replacement = right;
                if (!right) replacement = left;
                else if (left) {
                    uint32_t m = right;
                    while (memory.read<uint32_t>(m + 4)) m = memory.read<uint32_t>(m + 4);
                    memory.write<uint32_t>(m + 4, left);
                }
                memory.write<uint32_t>(link, replacement);
                heap_.free(node);
                // The parent, or something non-null for the root, as libc's.
                ret32(cpu, parent ? parent : rootp);
                return true;
            }
            parent = node;
            link = node + (c < 0 ? 4 : 8);
        }
        if (sym != "_tsearch") { ret32(cpu, 0); return true; }
        const uint32_t made = heap_.alloc(12);
        if (!made) { ret32(cpu, 0); return true; }
        memory.write<uint32_t>(made, key);
        memory.write<uint32_t>(made + 4, 0);
        memory.write<uint32_t>(made + 8, 0);
        memory.write<uint32_t>(link, made);
        ret32(cpu, made);
        return true;
    }
    if (sym == "_twalk") {
        // (root, action): action(node, VISIT, depth), with preorder, postorder
        // and endorder for an inner node and leaf for one with no children.
        const uint32_t root = a.next(), action = a.next();
        if (!root || !action) return true;
        std::string why;
        std::function<void(uint32_t, uint32_t)> walk = [&](uint32_t node, uint32_t depth) {
            if (!node || !why.empty() || depth > 4096) return;
            const uint32_t left = memory.read<uint32_t>(node + 4), right = memory.read<uint32_t>(node + 8);
            auto visit = [&](uint32_t how) {
                if (why.empty()) objc.callGuestPointer(action, {node, how, depth}, {}, nullptr, &why);
            };
            if (!left && !right) { visit(3 /* leaf */); return; }
            visit(0 /* preorder */);
            walk(left, depth + 1);
            visit(1 /* postorder */);
            walk(right, depth + 1);
            visit(2 /* endorder */);
        };
        walk(root, 0);
        if (!why.empty()) { if (err) *err = "twalk's action: " + why; return false; }
        return true;
    }
    // ---- fts: the host's walk, each entry mirrored in the guest's FTSENT
    //
    // The 32-bit FTSENT is the cycle, parent and link pointers, the number
    // and the pointer, the two paths, the errno and the symlink descriptor,
    // two lengths, the 64-bit inode at 40, the device, the link count, the
    // level, the info and two flag words, the stat pointer at 64 and the
    // name from 68. The guest's comparison is guest code fts would call from
    // inside its sort, and is not handed over: the order is the directory's
    // as the device's volume listed it, and the names below the root are
    // that volume's (hfsFtsCompare, hfsName).
    if (sym == "_fts_open" || sym == "_fts_read" || sym == "_fts_close" ||
        sym == "_fts_children") {
        constexpr uint32_t kFtsent = 68, kNameRoom = 256;
        if (sym == "_fts_open") {
            const uint32_t argv = a.next(), options = a.next(), compar = a.next();
            std::vector<std::string> paths;
            for (uint32_t p = argv; range(p, 4) && memory.read<uint32_t>(p) && paths.size() < 256; p += 4) {
                std::string path = gstr(memory.read<uint32_t>(p));
                if (std::string sys; guestSystemPath(path, &sys)) path = sys;
                paths.push_back(path);
            }
            std::vector<char*> argv_host;
            for (std::string& p : paths) argv_host.push_back(p.data());
            argv_host.push_back(nullptr);
            if (compar) {
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: fts_open's comparison is guest code and is not handed to fts; entries come in "
                           "the directory's order");
                }
            }
            // In the order the device's volume listed a directory, and so the
            // order fts on the device gave without a comparison of the guest's
            // (hfsFtsCompare): the host's own order came through.
            FTS* fts = ::fts_open(argv_host.data(), static_cast<int>(options) & ~FTS_NOCHDIR | FTS_NOCHDIR,
                                  hfsFtsCompare);
            if (!fts) return failWith(errno, 0);
            auto* w = new FtsWalk;
            w->fts = fts;
            fts_walks_.push_back(w);
            ret32(cpu, kFtsBase + static_cast<uint32_t>(fts_walks_.size()) - 1);
            return true;
        }
        const uint32_t h = a.next();
        const uint32_t i = h - kFtsBase;
        FtsWalk* w = i < fts_walks_.size() ? fts_walks_[i] : nullptr;
        if (!w) return failWith(EINVAL, sym == "_fts_close" ? UINT32_MAX : 0);
        if (sym == "_fts_close") {
            const int rc = ::fts_close(static_cast<FTS*>(w->fts));
            for (uint32_t b : w->blocks) heap_.free(b);
            delete w;
            fts_walks_[i] = nullptr;
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        auto mirrorOf = [&](const FTSENT* x) -> uint32_t {
            if (!x) return 0;
            uint32_t& g = w->entries[x];
            if (!g) {
                g = heap_.alloc(kFtsent + kNameRoom + PATH_MAX + kGuestStatSize);
                if (!g) return 0;
                memset(memory.host(g), 0, kFtsent + kNameRoom);
                w->blocks.push_back(g);
            }
            return g;
        };
        // One entry written into its mirror, which is the same block each time
        // fts hands back the same entry.
        auto fill = [&](const FTSENT* e) -> uint32_t {
            const uint32_t g = mirrorOf(e);
            if (!g) return 0;
            const uint32_t path_at = g + kFtsent + kNameRoom, stat_at = path_at + PATH_MAX;
            // The names below the root as the device's volume named them,
            // decomposed (hfsName); the root as the guest gave it.
            std::string path = e->fts_path ? e->fts_path : "";
            const FTSENT* root = e;
            while (root->fts_level > 0 && root->fts_parent) root = root->fts_parent;
            if (root != e && root->fts_pathlen < path.size())
                path = path.substr(0, root->fts_pathlen) +
                       hfsName(path.data() + root->fts_pathlen, path.size() - root->fts_pathlen);
            const std::string name =
                e->fts_level > 0 ? hfsName(e->fts_name, e->fts_namelen) : std::string(e->fts_name, e->fts_namelen);
            const size_t pn = std::min<size_t>(path.size(), PATH_MAX - 1);
            memory.writeBytes(path_at, path.data(), pn);
            memory.write<uint8_t>(path_at + static_cast<uint32_t>(pn), 0);
            memory.write<uint32_t>(g + 4, w->entries.count(e->fts_parent) ? w->entries[e->fts_parent] : 0);
            memory.write<uint32_t>(g + 8, 0);  // fts_link, which only a list of children sets
            memory.write<uint32_t>(g + 20, path_at);  // accpath: no chdir, so the same path
            memory.write<uint32_t>(g + 24, path_at);
            memory.write<int32_t>(g + 28, e->fts_errno);
            memory.write<int32_t>(g + 32, -1);
            memory.write<uint16_t>(g + 36, static_cast<uint16_t>(pn));
            const size_t nn = std::min<size_t>(name.size(), kNameRoom - 1);
            memory.write<uint16_t>(g + 38, static_cast<uint16_t>(nn));
            memory.write<uint64_t>(g + 40, e->fts_ino);
            memory.write<int32_t>(g + 48, e->fts_dev);
            memory.write<uint16_t>(g + 52, static_cast<uint16_t>(e->fts_nlink));
            memory.write<int16_t>(g + 54, e->fts_level);
            memory.write<uint16_t>(g + 56, e->fts_info);
            memory.write<uint16_t>(g + 58, e->fts_flags);
            memory.write<uint16_t>(g + 60, e->fts_instr);
            if (e->fts_statp) {
                writeGuestStat(memory, stat_at, *e->fts_statp);
                memory.write<uint32_t>(g + 64, stat_at);
            } else {
                memory.write<uint32_t>(g + 64, 0);
            }
            memory.writeBytes(g + 68, name.data(), nn);
            memory.write<uint8_t>(g + 68 + static_cast<uint32_t>(nn), 0);
            return g;
        };
        // The current directory's entries as fts links them, each mirrored
        // and the mirrors linked the same way. A game lists its save folder
        // with it.
        if (sym == "_fts_children") {
            const int options = static_cast<int>(a.next());
            errno = 0;
            FTSENT* first = ::fts_children(static_cast<FTS*>(w->fts), options);
            if (!first) {
                if (errno) return failWith(errno, 0);
                ret32(cpu, 0);
                return true;
            }
            uint32_t head = 0, prev = 0;
            for (FTSENT* x = first; x; x = x->fts_link) {
                const uint32_t g = fill(x);
                if (!g) return failWith(ENOMEM, 0);
                if (prev) memory.write<uint32_t>(prev + 8, g);
                else head = g;
                prev = g;
            }
            ret32(cpu, head);
            return true;
        }
        FTSENT* e = ::fts_read(static_cast<FTS*>(w->fts));
        if (!e) {
            if (errno) return failWith(errno, 0);
            ret32(cpu, 0);
            return true;
        }
        const uint32_t g = fill(e);
        if (!g) return failWith(ENOMEM, 0);
        ret32(cpu, g);
        return true;
    }
    // ---- DNS-SD's record query, on the host's daemon
    //
    // The reference is a handle; its socket is the host's descriptor, which
    // the guest may select on; and the reply is the guest's callback, entered
    // from inside DNSServiceProcessResult with the name and the record's
    // bytes in guest copies that live for the call.
    if (sym == "_DNSServiceQueryRecord") {
        const uint32_t out = a.next(), flags = a.next(), iface = a.next();
        const std::string name = gstr(a.next());
        const uint16_t type = static_cast<uint16_t>(a.next()), klass = static_cast<uint16_t>(a.next());
        const uint32_t fn = a.next(), context = a.next();
        if (!range(out, 4) || !fn) { ret32(cpu, static_cast<uint32_t>(kDNSServiceErr_BadParam)); return true; }
        auto* q = new DnsQuery{this, &objc, nullptr, fn, context, 0};
        DNSServiceRef ref = nullptr;
        const DNSServiceErrorType e = DNSServiceQueryRecord(
            &ref, flags, iface, name.c_str(), type, klass,
            [](DNSServiceRef, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType code, const char* full,
               uint16_t rrtype, uint16_t rrclass, uint16_t rdlen, const void* rdata, uint32_t ttl, void* c) {
                auto* q = static_cast<DnsQuery*>(c);
                GuestMemory& gm = *q->self->heap_.memory();
                const size_t n = full ? strlen(full) + 1 : 0;
                const uint32_t name_at = n ? q->self->heap_.alloc(static_cast<uint32_t>(n)) : 0;
                const uint32_t data_at = rdlen ? q->self->heap_.alloc(rdlen) : 0;
                if (name_at) memcpy(gm.host(name_at), full, n);
                if (data_at) memcpy(gm.host(data_at), rdata, rdlen);
                std::string why;
                if (!q->objc->callGuestPointer(q->fn,
                                        {q->handle, f, ifi, static_cast<uint32_t>(code), name_at, rrtype, rrclass,
                                         rdlen, data_at, ttl, q->context},
                                        {}, nullptr, &why))
                    NSLog(@"ios32: a DNS-SD reply callback did not run: %s", why.c_str());
                if (name_at) q->self->heap_.free(name_at);
                if (data_at) q->self->heap_.free(data_at);
            },
            q);
        if (e != kDNSServiceErr_NoError || !ref) {
            delete q;
            memory.write<uint32_t>(out, 0);
            ret32(cpu, static_cast<uint32_t>(e));
            return true;
        }
        q->ref = ref;
        dns_queries_.push_back(q);
        q->handle = kDnsQueryBase + static_cast<uint32_t>(dns_queries_.size()) - 1;
        memory.write<uint32_t>(out, q->handle);
        ret32(cpu, 0);
        return true;
    }
    // The rest of DNS-SD's operations the 1,346-app survey found -- browse,
    // resolve, register and the NAT mapping, seven apps' Bonjour -- on the
    // same daemon and the same kind of reference: each replies through the
    // guest's callback from inside DNSServiceProcessResult, its strings in
    // guest copies that live for the call.
    {
        auto copyIn = [](LibcBridge* self, const void* p, size_t n) -> uint32_t {
            if (!p || !n) return 0;
            const uint32_t at = self->heap_.alloc(static_cast<uint32_t>(n));
            if (at) memcpy(self->heap_.memory()->host(at), p, n);
            return at;
        };
        auto copyStr = [copyIn](LibcBridge* self, const char* s) -> uint32_t {
            return s ? copyIn(self, s, strlen(s) + 1) : 0;
        };
        auto reply = [](DnsQuery* q, std::initializer_list<uint32_t> args, std::initializer_list<uint32_t> owned) {
            std::vector<uint32_t> v(args);
            v.push_back(q->context);
            std::string why;
            if (!q->objc->callGuestPointer(q->fn, v, {}, nullptr, &why))
                NSLog(@"ios32: a DNS-SD reply callback did not run: %s", why.c_str());
            for (uint32_t at : owned)
                if (at) q->self->heap_.free(at);
        };
        auto adopt = [&](DnsQuery* q, DNSServiceErrorType e, DNSServiceRef ref, uint32_t out) {
            if (e != kDNSServiceErr_NoError || !ref) {
                delete q;
                memory.write<uint32_t>(out, 0);
                ret32(cpu, static_cast<uint32_t>(e));
                return true;
            }
            q->ref = ref;
            dns_queries_.push_back(q);
            q->handle = kDnsQueryBase + static_cast<uint32_t>(dns_queries_.size()) - 1;
            memory.write<uint32_t>(out, q->handle);
            ret32(cpu, 0);
            return true;
        };
        // Captureless, because the daemon's callbacks are C function pointers;
        // these reach the helpers above through statics of the same shape.
        static decltype(copyStr) s_copyStr = copyStr;
        static decltype(copyIn) s_copyIn = copyIn;
        static decltype(reply) s_reply = reply;
        if (sym == "_DNSServiceBrowse") {
            const uint32_t out = a.next(), flags = a.next(), iface = a.next();
            const std::string type = gstr(a.next());
            const uint32_t dom = a.next();
            const std::string domain = dom ? gstr(dom) : std::string();
            const uint32_t fn = a.next(), context = a.next();
            if (!range(out, 4) || !fn) { ret32(cpu, static_cast<uint32_t>(kDNSServiceErr_BadParam)); return true; }
            auto* q = new DnsQuery{this, &objc, nullptr, fn, context, 0};
            // A type the launcher's NSBonjourServices does not list is
            // refused on a device; see bonjour_types.h.
            sayUnlistedBonjourType("DNSServiceBrowse", "browses for", type);
            // Which the guest's iOS never did: its browse began, and its
            // socket had nothing to read.
            if (bonjourSearchFindsNobody(type) && ::socketpair(AF_UNIX, SOCK_STREAM, 0, q->nobody) == 0) {
                for (int fd : q->nobody) fcntl(fd, F_SETFD, FD_CLOEXEC);
                dns_queries_.push_back(q);
                q->handle = kDnsQueryBase + static_cast<uint32_t>(dns_queries_.size()) - 1;
                memory.write<uint32_t>(out, q->handle);
                ret32(cpu, 0);
                return true;
            }
            // And the first browse of a listed type puts up the system's local
            // network prompt, which the guest's iOS never showed.
            noteGuestBonjourUse("DNSServiceBrowse", type, true);
            DNSServiceRef ref = nullptr;
            const DNSServiceErrorType e = DNSServiceBrowse(
                &ref, flags, iface, type.c_str(), dom ? domain.c_str() : nullptr,
                [](DNSServiceRef, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType code, const char* name,
                   const char* regtype, const char* replyDomain, void* c) {
                    auto* q = static_cast<DnsQuery*>(c);
                    const uint32_t n = s_copyStr(q->self, name), t = s_copyStr(q->self, regtype),
                                   d = s_copyStr(q->self, replyDomain);
                    s_reply(q, {q->handle, f, ifi, static_cast<uint32_t>(code), n, t, d}, {n, t, d});
                },
                q);
            return adopt(q, e, ref, out);
        }
        if (sym == "_DNSServiceResolve") {
            const uint32_t out = a.next(), flags = a.next(), iface = a.next();
            const std::string name = gstr(a.next()), type = gstr(a.next()), domain = gstr(a.next());
            const uint32_t fn = a.next(), context = a.next();
            if (!range(out, 4) || !fn) { ret32(cpu, static_cast<uint32_t>(kDNSServiceErr_BadParam)); return true; }
            auto* q = new DnsQuery{this, &objc, nullptr, fn, context, 0};
            // A resolve goes on the network too; whether the system asks at
            // one has not been seen, so the window it opens may be one.
            noteGuestBonjourUse("DNSServiceResolve", type, false);
            DNSServiceRef ref = nullptr;
            const DNSServiceErrorType e = DNSServiceResolve(
                &ref, flags, iface, name.c_str(), type.c_str(), domain.c_str(),
                [](DNSServiceRef, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType code, const char* full,
                   const char* host, uint16_t port, uint16_t txt_len, const unsigned char* txt, void* c) {
                    auto* q = static_cast<DnsQuery*>(c);
                    const uint32_t n = s_copyStr(q->self, full), h = s_copyStr(q->self, host),
                                   t = s_copyIn(q->self, txt, txt_len);
                    s_reply(q, {q->handle, f, ifi, static_cast<uint32_t>(code), n, h, port, txt_len, t},
                            {n, h, t});
                },
                q);
            return adopt(q, e, ref, out);
        }
        // (ref*, flags, iface, name, type, domain, host, port, txtLen, txt,
        // callback, context): the last six on the stack.
        if (sym == "_DNSServiceRegister") {
            const uint32_t out = a.next(), flags = a.next(), iface = a.next();
            const uint32_t gname = a.next(), gtype = a.next(), gdom = a.next(), ghost = a.next();
            const uint16_t port = static_cast<uint16_t>(a.next()), txt_len = static_cast<uint16_t>(a.next());
            const uint32_t txt = a.next(), fn = a.next(), context = a.next();
            if (!range(out, 4) || (txt_len && !range(txt, txt_len))) {
                ret32(cpu, static_cast<uint32_t>(kDNSServiceErr_BadParam));
                return true;
            }
            const std::string name = gname ? gstr(gname) : std::string(), type = gstr(gtype);
            const std::string domain = gdom ? gstr(gdom) : std::string(), host = ghost ? gstr(ghost) : std::string();
            auto* q = new DnsQuery{this, &objc, nullptr, fn, context, 0};
            sayUnlistedBonjourType("DNSServiceRegister", "advertises", type);
            noteGuestBonjourUse("DNSServiceRegister", type, true);
            DNSServiceRef ref = nullptr;
            const DNSServiceErrorType e = DNSServiceRegister(
                &ref, flags, iface, gname ? name.c_str() : nullptr, type.c_str(), gdom ? domain.c_str() : nullptr,
                ghost ? host.c_str() : nullptr, port, txt_len, txt_len ? memory.host(txt) : nullptr,
                fn ? [](DNSServiceRef, DNSServiceFlags f, DNSServiceErrorType code, const char* name,
                        const char* regtype, const char* domain, void* c) {
                    auto* q = static_cast<DnsQuery*>(c);
                    const uint32_t n = s_copyStr(q->self, name), t = s_copyStr(q->self, regtype),
                                   d = s_copyStr(q->self, domain);
                    s_reply(q, {q->handle, f, static_cast<uint32_t>(code), n, t, d}, {n, t, d});
                } : nullptr,
                q);
            return adopt(q, e, ref, out);
        }
        // (ref*, flags, iface, protocol, internal, external, ttl, callback,
        // context): the ports in network order, as they come back.
        if (sym == "_DNSServiceNATPortMappingCreate") {
            const uint32_t out = a.next(), flags = a.next(), iface = a.next(), proto = a.next();
            const uint16_t internal = static_cast<uint16_t>(a.next()), external = static_cast<uint16_t>(a.next());
            const uint32_t ttl = a.next(), fn = a.next(), context = a.next();
            if (!range(out, 4) || !fn) { ret32(cpu, static_cast<uint32_t>(kDNSServiceErr_BadParam)); return true; }
            auto* q = new DnsQuery{this, &objc, nullptr, fn, context, 0};
            DNSServiceRef ref = nullptr;
            const DNSServiceErrorType e = DNSServiceNATPortMappingCreate(
                &ref, flags, iface, proto, internal, external, ttl,
                [](DNSServiceRef, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType code, uint32_t addr,
                   DNSServiceProtocol p, uint16_t in_port, uint16_t ex_port, uint32_t t, void* c) {
                    auto* q = static_cast<DnsQuery*>(c);
                    s_reply(q, {q->handle, f, ifi, static_cast<uint32_t>(code), addr, p, in_port, ex_port, t}, {});
                },
                q);
            return adopt(q, e, ref, out);
        }
        // TXT records, read where the guest keeps them: a value pointer comes
        // back as the guest address of the same byte.
        if (sym == "_TXTRecordGetCount") {
            const uint16_t len = static_cast<uint16_t>(a.next());
            const uint32_t txt = a.next();
            ret32(cpu, len && range(txt, len) ? TXTRecordGetCount(len, memory.host(txt)) : 0u);
            return true;
        }
        if (sym == "_TXTRecordContainsKey") {
            const uint16_t len = static_cast<uint16_t>(a.next());
            const uint32_t txt = a.next();
            const std::string key = gstr(a.next());
            ret32(cpu, len && range(txt, len) ? TXTRecordContainsKey(len, memory.host(txt), key.c_str()) : 0u);
            return true;
        }
        if (sym == "_TXTRecordGetValuePtr") {
            const uint16_t len = static_cast<uint16_t>(a.next());
            const uint32_t txt = a.next();
            const std::string key = gstr(a.next());
            const uint32_t value_len = a.next();
            uint8_t vl = 0;
            const void* v = len && range(txt, len) ? TXTRecordGetValuePtr(len, memory.host(txt), key.c_str(), &vl) : nullptr;
            if (value_len && range(value_len, 1)) memory.write<uint8_t>(value_len, vl);
            ret32(cpu, v ? txt + static_cast<uint32_t>(static_cast<const uint8_t*>(v) - memory.host(txt)) : 0u);
            return true;
        }
        // (len, txt, index, keyBufLen, key, valueLen*, value**): the last
        // three on the stack.
        if (sym == "_TXTRecordGetItemAtIndex") {
            const uint16_t len = static_cast<uint16_t>(a.next());
            const uint32_t txt = a.next();
            const uint16_t index = static_cast<uint16_t>(a.next()), key_room = static_cast<uint16_t>(a.next());
            const uint32_t key = a.next(), value_len = a.next(), value = a.next();
            if (!len || !range(txt, len) || !key_room || !range(key, key_room)) {
                ret32(cpu, static_cast<uint32_t>(kDNSServiceErr_BadParam));
                return true;
            }
            uint8_t vl = 0;
            const void* v = nullptr;
            const DNSServiceErrorType e = TXTRecordGetItemAtIndex(
                len, memory.host(txt), index, key_room, reinterpret_cast<char*>(memory.host(key)), &vl, &v);
            if (value_len && range(value_len, 1)) memory.write<uint8_t>(value_len, vl);
            if (value && range(value, 4))
                memory.write<uint32_t>(value, v ? txt + static_cast<uint32_t>(static_cast<const uint8_t*>(v) -
                                                                         memory.host(txt))
                                             : 0u);
            ret32(cpu, static_cast<uint32_t>(e));
            return true;
        }
    }
    if (sym == "_DNSServiceRefSockFD" || sym == "_DNSServiceProcessResult" || sym == "_DNSServiceRefDeallocate") {
        const uint32_t h = a.next();
        const uint32_t i = h - kDnsQueryBase;
        DnsQuery* q = i < dns_queries_.size() ? dns_queries_[i] : nullptr;
        if (!q) {
            ret32(cpu, sym == "_DNSServiceRefSockFD" ? UINT32_MAX : static_cast<uint32_t>(kDNSServiceErr_BadReference));
            return true;
        }
        if (sym == "_DNSServiceRefSockFD") {
            const int fd = q->socket();
            if (fd >= 0) fds_.insert(static_cast<uint32_t>(fd));
            ret32(cpu, static_cast<uint32_t>(fd));
            return true;
        }
        if (sym == "_DNSServiceProcessResult") {
            const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
            DNSServiceErrorType e = kDNSServiceErr_NoError;
            char none;
            if (q->ref) e = DNSServiceProcessResult(static_cast<DNSServiceRef>(q->ref));
            else (void)::read(q->socket(), &none, 1);  // until the browse is let go of
            objc.regainGuestTurn(lent);
            ret32(cpu, static_cast<uint32_t>(e));
            return true;
        }
        const int fd = q->socket();
        if (fd >= 0) fds_.erase(static_cast<uint32_t>(fd));
        q->letGo();
        delete q;
        dns_queries_[i] = nullptr;
        return true;
    }
    // ---- CoreFoundation's public odds and ends, and the private calls it
    // and CFNetwork exported that an app of this era reached for
    if (sym == "_CFLog") {
        // (level, format, ...): the format said as it is, with the level;
        // the arguments are the guest's, and what CFLog would make of them
        // is CFStringCreateWithFormat's business, which the log can spare.
        const uint32_t level = a.next();
        auto fmt = (NSString*)objc.objectFor(a.next());
        NSLog(@"ios32: guest CFLog(%u) %@", level, fmt ?: @"(null)");
        return true;
    }
    if (sym == "_CFBundleGetFunctionPointerForName") {
        // dlsym's answer, for any bundle: the guest's own export, or a trap
        // for a function a bridge answers, or null.
        a.next();
        auto name = (NSString*)objc.objectFor(a.next());
        const std::string text = name.UTF8String ?: "";
        const uint32_t at = text.empty() ? 0 : heap_.alloc(static_cast<uint32_t>(text.size()) + 1);
        if (!at) { ret32(cpu, 0); return true; }
        memcpy(memory.host(at), text.c_str(), text.size() + 1);
        cpu.r[0] = 0;
        cpu.r[1] = at;
        const bool ok = call("_dlsym", interpreter, objc, err);
        heap_.free(at);
        return ok;
    }
    if (sym == "_CFCopySearchPathForDirectoriesInDomains") {
        // (directory, domains, expand tilde) -> CFURLs, the guest's own
        // container standing where the launcher's home is.
        const uint32_t dir = a.next(), domains = a.next();
        a.next();
        NSArray* paths = NSSearchPathForDirectoriesInDomains(static_cast<NSSearchPathDirectory>(dir),
                                                             static_cast<NSSearchPathDomainMask>(domains), YES);
        NSString* home = NSHomeDirectory();
        NSString* guest = objc.guestHome().empty() ? nil : [NSString stringWithUTF8String:objc.guestHome().c_str()];
        NSMutableArray* urls = [NSMutableArray array];
        for (NSString* p in paths) {
            NSString* q = guest && [p hasPrefix:home] ? [guest stringByAppendingString:[p substringFromIndex:home.length]] : p;
            [urls addObject:[NSURL fileURLWithPath:q isDirectory:YES]];
        }
        ret32(cpu, objc.handleFor((void*)[urls copy]));
        return true;
    }
    if (sym == "_CFReadStreamCreateWithFTPURL") {
        a.next();
        auto url = (CFURLRef)objc.objectFor(a.next());
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CFReadStreamRef rs = url ? CFReadStreamCreateWithFTPURL(nullptr, url) : nullptr;
#pragma clang diagnostic pop
        ret32(cpu, rs ? objc.handleFor((void*)rs) : 0);
        return true;
    }
    // A CFURLRequest is an NSURLRequest and a CFURLResponse an
    // NSURLResponse, toll-free, so these private spellings are the public
    // methods.
    if (sym == "_CFURLRequestGetURL" || sym == "_CFURLResponseGetURL") {
        id o = (id)objc.objectFor(a.next());
        NSURL* u = [o respondsToSelector:@selector(URL)] ? [o URL] : nil;
        ret32(cpu, u ? objc.handleFor((void*)u) : 0);
        return true;
    }
    if (sym == "_CFURLRequestCreateMutableCopy") {
        a.next();
        id o = (id)objc.objectFor(a.next());
        id copy = [o isKindOfClass:[NSURLRequest class]] ? [o mutableCopy] : nil;
        ret32(cpu, copy ? objc.handleFor((void*)copy) : 0);
        return true;
    }
    if (sym == "_CFURLRequestSetURL") {
        id o = (id)objc.objectFor(a.next());
        auto u = (NSURL*)objc.objectFor(a.next());
        if ([o isKindOfClass:[NSMutableURLRequest class]] && u) [(NSMutableURLRequest*)o setURL:u];
        return true;
    }
    if (sym == "__CFBundleCopyBundleURLForExecutableURL") {
        auto u = (NSURL*)objc.objectFor(a.next());
        NSURL* dir = u ? [u URLByDeletingLastPathComponent] : nil;
        ret32(cpu, dir ? objc.handleFor((void*)[dir copy]) : 0);
        return true;
    }
    // A CF type of the guest's own would be guest callbacks the runtime
    // calls from anywhere; it is refused at registration with the type ID
    // that means not a type, and an instance of it is never made.
    if (sym == "__CFRuntimeRegisterClass" || sym == "__CFRuntimeCreateInstance" || sym == "_CFMessagePortCreateLocal" ||
        sym == "_CFPhoneNumberCreate" || sym == "_CFPhoneNumberCopyFormattedRepresentation" ||
        sym == "_CFPlugInInstanceCreate" || sym == "_CFURLProtocolGetClient" || sym == "_CFURLProtocolGetRequest" ||
        sym == "_CFURLResponseCreate" || sym == "__CFURLCopyComponents" || sym == "__CFURLCreateFromComponents") {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_CFURLProtocolRegisterImplementation" || sym == "_CFURLProtocolUnregisterImplementation") {
        return true;
    }
    // ---- AppSupport, CoreTelephony, SpringBoardServices, StoreServices and
    // UIKit's private corners: the answers a device with no SIM, no mail
    // account and no way out of the sandbox gives.
    if (sym == "_CPCanSendMail" || sym == "_CPMailComposeControllerHasAutosavedMessage" ||
        sym == "_CTSIMSupportCopyMobileSubscriberIdentity" || sym == "_CTSettingCopyMyPhoneNumber" ||
        sym == "_SBSCopyLocalizedApplicationNameForDisplayIdentifier" || sym == "_SSAssetTypeForDownloadKind" ||
        sym == "_SUWebScriptNameForKey" || sym == "_GSSystemHasCapability" || sym == "_MGCopyAnswer" ||
        sym == "_UIDateFormatStringForFormatType" || sym == "_AOSNotificationAddAccount" ||
        sym == "_AOSNotificationRemoveAccount" || sym == "_AOSNotificationRetrieveCurrentAccount" ||
        sym == "_SecKeyCreateRSAPublicKey" || sym == "_BOMCopierNew" || sym == "_BOMCopierCountFilesInArchive" ||
        sym == "_BOMCopierUserData" || sym == "_dns_parse_resource_record") {
        ret32(cpu, 0);
        return true;
    }
    // The VPN configuration API of iOS 6 -- VPNConfigurationCreate, CopyAll,
    // EnableVPNType, ConnectionStart and the rest -- which a VPN client of
    // that day was entitled to and this launcher is not: there is no VPN to
    // configure. Every one is answered as a system with none answers: no
    // configuration, nothing enabled, nothing started. Answered rather than
    // left unbridged, because an unbridged import stops the guest where it
    // is: a client that asks VPNConfigurationEnableVPNType before its delegate
    // has launched never shows a screen.
    if (sym.compare(0, 17, "_VPNConfiguration") == 0) {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_SBSLaunchApplicationWithIdentifier" || sym == "_BOMCopierCopyWithOptions") {
        ret32(cpu, 1);
        return true;
    }
    if (sym == "_BOMCopierFree" || sym == "_BOMCopierSetCopyFileFinishedHandler" ||
        sym == "_BOMCopierSetCopyFileStartedHandler" || sym == "_BOMCopierSetCopyFileUpdateHandler" ||
        sym == "_BOMCopierSetFatalErrorHandler" || sym == "_BOMCopierSetFatalFileErrorHandler" ||
        sym == "_BOMCopierSetFileConflictErrorHandler" || sym == "_BOMCopierSetFileErrorHandler" ||
        sym == "_BOMCopierSetUserData" || sym == "_dns_free_resource_record") {
        return true;
    }
    if (sym == "_CPGetDeviceRegionCode" || sym == "_CPPhoneNumberCopyHomeCountryCode") {
        // The region the person's locale names: a Get as the uppercase code,
        // a Copy as the lowercase one phone numbers are keyed by.
        NSString* code = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode] ?: @"US";
        if (sym == "_CPPhoneNumberCopyHomeCountryCode") code = [[code lowercaseString] copy];
        ret32(cpu, objc.handleFor((void*)code));
        return true;
    }
    if (sym == "_CPPhoneNumbersEqual") {
        auto x = (NSString*)objc.objectFor(a.next());
        auto y = (NSString*)objc.objectFor(a.next());
        ret32(cpu, x && y && [x isEqual:y] ? 1u : 0u);
        return true;
    }
    if (sym == "_UIFormattedPhoneNumberFromString" || sym == "_UIUnformattedPhoneNumberFromString") {
        // Formatting a number is the phone's country's business, which this
        // side does not know: the number comes back as the guest gave it.
        auto text = (NSString*)objc.objectFor(a.next());
        ret32(cpu, text ? objc.handleFor((void*)[[text copy] autorelease]) : 0);
        return true;
    }
    if (sym == "_ISWeakLinkedClassForString") {
        // (name, framework): the class if this process has it, which is the
        // whole of what weak linking asks.
        auto name = (NSString*)objc.objectFor(a.next());
        a.next();
        Class c = name ? NSClassFromString(name) : nil;
        ret32(cpu, c ? objc.handleFor((void*)c) : 0);
        return true;
    }
    // WebKit's web thread is never a thread of its own here: every call
    // is already on it, so each runs now, a block by its invoke.
    if (sym == "_WebThreadNotCurrent") {
        ret32(cpu, 1);
        return true;
    }
    if (sym == "_WebThreadRun" || sym == "_WebThreadRunOnMainThread") {
        const uint32_t block = a.next();
        if (block && range(block, 16)) {
            std::string why;
            if (!objc.callGuestPointer(memory.read<uint32_t>(block + 12), {block}, {}, nullptr, &why))
                NSLog(@"ios32: %s's block did not run: %s", sym.c_str() + 1, why.c_str());
        }
        return true;
    }
    if (sym == "_WebThreadCallAPI" || sym == "_WebThreadMakeNSInvocation") {
        ret32(cpu, 0);
        return true;
    }
    // ---- private frameworks, which no app of this era could rely on and no
    // sandboxed one reaches now: every one answers that it has nothing.
    // GraphicsServices' keyboard question is no, WebKit's web thread is never
    // the current one and its lock is nobody's, lockdown has no connection,
    // SpringBoard opens no sensitive URL, StoreServices has no identifier,
    // AppleAccount no accounts, and MediaToolbox's JPEG surfaces fail.
    if (sym == "_GSEventIsHardwareKeyboardAttached" || sym == "_WebThreadIsCurrent" ||
        sym == "_lockdown_connect" || sym == "_SBSOpenSensitiveURL" ||
        sym == "_SSGetItemIdentifierFromValue" || sym == "_AOSNotificationRetrieveAllAccounts") {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_WebThreadLock" || sym == "_WebThreadUnlock" || sym == "_lockdown_disconnect") {
        return true;
    }
    if (sym == "_lockdown_copy_value") {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_FigCreateIOSurfaceFromJPEG" || sym == "_FigAspenCreateJPEGOutputIOSurface") {
        ret32(cpu, static_cast<uint32_t>(-12780));  // kFigErrorUnsupported's family: not here
        return true;
    }
    // ---- the two-app stretch of libc
    if (sym == "___isfinited" || sym == "___signbitf" || sym == "___signbitd") {
        const double v = sym == "___signbitf" ? static_cast<double>(a.nextf()) : a.nextd();
        ret32(cpu, sym == "___isfinited" ? (std::isfinite(v) ? 1u : 0u) : (std::signbit(v) ? 1u : 0u));
        return true;
    }
    // The float spellings of the same family, and isnormal; the SDK of the
    // era called these out of line where a later one inlines them.
    if (sym == "___isfinitef" || sym == "___isnormalf") {
        const float v = a.nextf();
        ret32(cpu, (sym == "___isfinitef" ? std::isfinite(v) : std::isnormal(v)) ? 1u : 0u);
        return true;
    }
    if (sym == "___isnormald") {
        ret32(cpu, std::isnormal(a.nextd()) ? 1u : 0u);
        return true;
    }
    // libgcc's key manager: process-wide pointers by key, which the old
    // unwinder kept its object list in. The lock is the guest's turn here.
    if (sym == "__keymgr_get_and_lock_processwide_ptr") {
        auto it = keymgr_.find(a.next());
        ret32(cpu, it == keymgr_.end() ? 0u : it->second);
        return true;
    }
    if (sym == "__keymgr_get_and_lock_processwide_ptr_2") {
        const uint32_t key = a.next(), out = a.next();
        auto it = keymgr_.find(key);
        if (range(out, 4)) memory.write<uint32_t>(out, it == keymgr_.end() ? 0u : it->second);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "__keymgr_set_and_unlock_processwide_ptr") {
        const uint32_t key = a.next();
        keymgr_[key] = a.next();
        ret32(cpu, 0);
        return true;
    }
    if (sym == "__keymgr_unlock_processwide_ptr") {
        ret32(cpu, 0);
        return true;
    }
    // The multibyte conversions in the C locale, which is the one this libc
    // has (mbstowcs counts a character a byte): a byte is a character, and a
    // character past 0xff has no byte.
    if (sym == "_wctomb") {
        const uint32_t s = a.next(), wc = a.next();
        if (!s) { ret32(cpu, 0); return true; }
        if (wc > 0xFF) return failWith(EILSEQ, UINT32_MAX);
        if (!range(s, 1)) return bail("wctomb");
        memory.write<uint8_t>(s, static_cast<uint8_t>(wc));
        ret32(cpu, 1);
        return true;
    }
    if (sym == "_mbtowc" || sym == "_mblen") {
        const uint32_t pwc = sym == "_mbtowc" ? a.next() : 0;
        const uint32_t s = a.next(), n = a.next();
        if (!s) { ret32(cpu, 0); return true; }
        if (!n || !range(s, 1)) { ret32(cpu, UINT32_MAX); return true; }
        const uint8_t c = memory.read<uint8_t>(s);
        if (pwc && range(pwc, 4)) memory.write<uint32_t>(pwc, c);
        ret32(cpu, c ? 1u : 0u);
        return true;
    }
    // wcsrtombs(dst, &src, len, state): to a NUL or len bytes; with no dst,
    // only counted. *src goes to null once the terminator is converted.
    if (sym == "_wcsrtombs") {
        const uint32_t dst = a.next(), srcp = a.next(), len = a.next();
        if (!range(srcp, 4)) return bail("wcsrtombs");
        uint32_t src = memory.read<uint32_t>(srcp), n = 0;
        for (;; src += 4) {
            if (dst && n >= len) break;
            if (!range(src, 4)) return bail("wcsrtombs");
            const uint32_t wc = memory.read<uint32_t>(src);
            if (wc > 0xFF) {
                if (dst) memory.write<uint32_t>(srcp, src);
                return failWith(EILSEQ, UINT32_MAX);
            }
            if (dst) {
                if (!range(dst + n, 1)) return bail("wcsrtombs");
                memory.write<uint8_t>(dst + n, static_cast<uint8_t>(wc));
            }
            if (!wc) {
                if (dst) memory.write<uint32_t>(srcp, 0);
                break;
            }
            ++n;
        }
        if (dst && n >= len) memory.write<uint32_t>(srcp, src);
        ret32(cpu, n);
        return true;
    }
    // ecvt and fcvt: (value, ndigit, &decpt, &sign), the digits in a buffer
    // of the library's, one per function and overwritten by the next call,
    // as on the device.
    if (sym == "_ecvt" || sym == "_fcvt") {
        const double v = a.nextd();
        const int nd = static_cast<int>(a.next());
        const uint32_t decpt = a.next(), sign = a.next();
        int dp = 0, sg = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        const char* digits = sym == "_ecvt" ? ::ecvt(v, nd, &dp, &sg) : ::fcvt(v, nd, &dp, &sg);
#pragma clang diagnostic pop
        uint32_t& buf = libc_text_cells_[sym == "_ecvt" ? "\1ecvt" : "\1fcvt"];
        if (!buf) buf = heap_.alloc(352);
        if (!buf || !digits) { ret32(cpu, 0); return true; }
        const size_t k = std::min<size_t>(strlen(digits), 351);
        memory.writeBytes(buf, digits, k);
        memory.write<uint8_t>(buf + static_cast<uint32_t>(k), 0);
        if (range(decpt, 4)) memory.write<int32_t>(decpt, dp);
        if (range(sign, 4)) memory.write<int32_t>(sign, sg);
        ret32(cpu, buf);
        return true;
    }
    if (sym == "_host_get_clock_service") {
        // (host, clock id, &service): the service is a name for the clock,
        // which clock_get_time answers by.
        a.next();
        const uint32_t id = a.next(), out = a.next();
        if (range(out, 4)) memory.write<uint32_t>(out, 0xC10C0000u | (id & 0xFF));
        ret32(cpu, 0);
        return true;
    }
