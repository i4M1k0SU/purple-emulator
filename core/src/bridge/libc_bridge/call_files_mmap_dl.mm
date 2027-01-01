// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: stat, mmap, directories, dlopen, and the first of the Mach calls.
    case 197: {
    if (sym == "_stat" || sym == "_lstat" || sym == "_fstat") {
        struct stat found {};
        uint32_t out = 0;
        int got;
        if (sym == "_fstat") {
            uint32_t fd = a.next();
            out = a.next();
            if (!ownFd(fd)) return fail(EBADF);
            got = ::fstat(static_cast<int>(fd), &found);
        } else {
            std::string path = gstr(a.next());
            out = a.next();
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
            got = sym == "_stat" ? ::stat(path.c_str(), &found)
                                 : ::lstat(path.c_str(), &found);
        }
        if (got != 0) return fail(errno);
        range(out, kGuestStatSize);
        if (overflow) return bail(sym.c_str());
        writeGuestStat(memory, out, found);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 198
    // ---- memory mappings
    //
    // A managed runtime asks for its heap this way rather than through malloc,
    // and expects to be able to place, release and re-protect it a page at a
    // time. All of that happens inside the arena: the guest holds 32-bit
    // pointers, so a host mapping is no more use to it here than a host malloc
    // would be to the allocator above.
    case 198: {
    if (sym == "_mmap") {
        // MAP_FIXED, MAP_ANON and MAP_SHARED, spelled out because the host's
        // own headers are describing a different address space than the one
        // being served. PROT_WRITE for the same reason.
        constexpr uint32_t kMapFixed = 0x0010, kMapAnon = 0x1000,
                           kMapShared = 0x0001, kProtWrite = 0x02;
        uint32_t at = a.next(), length = a.next();
        // Protection is read, because it is half of what says whether the
        // guest means to write through this mapping and expects the file to
        // hear about it -- and because anonymous memory asked for with no
        // access at all is the one protection that is kept: it is recorded,
        // and enforced for a guest that has asked to be sent the fault. See
        // GuestMappings.
        uint32_t prot = a.next();
        uint32_t flags = a.next();
        int32_t fd = static_cast<int32_t>(a.next());
        uint64_t offset = a.next64();

        // MAP_FIXED replaces whatever held those pages, so a shared file
        // mapping under them stops existing here the same as it would under
        // munmap -- and has to be written back and forgotten before that
        // happens. Left in the table it would name arena bytes that now belong
        // to something else, and the next flush would put those bytes into the
        // old file. Nothing observed does this; it is one line to not have to
        // reason about it again.
        if ((flags & kMapFixed) && at) releaseFileMappings(at, length);

        // A file mapped shared is the file: a store through one mapping is
        // read through every other and by read(2), and what anybody writes in
        // the file is read here, with nothing to be told. Realm is made of it
        // -- it maps its lock file and its database several times over, from
        // several threads, writes through one mapping and reads what the
        // header names through another -- and over copies of the file, as
        // these were, a thread read a transaction's new top reference through
        // a mapping older than the array it names, and Realm aborted.
        uint32_t of_the_file = 0;
        if ((flags & kMapShared) && !(flags & (kMapFixed | kMapAnon)) && fd >= 0) {
            if (!ownFd(static_cast<uint32_t>(fd))) return fail(EBADF);
            int why = 0;
            of_the_file = mappings_.mapFile(fd, offset, length, (prot & kProtWrite) != 0, &why);
            // Refused for what the descriptor was opened for. Anything else is
            // something the host does not map, and is read into a copy below.
            if (!of_the_file && why == EACCES) return fail(EACCES);
        }

        // No access, anonymous: a reservation, or a guard the guest means to
        // fault on. Placed where a host page can be closed for it when the
        // guest names no address, and recorded either way.
        const bool closed = prot == 0 && (flags & kMapAnon);
        uint32_t got = of_the_file                     ? of_the_file
                       : closed && !(flags & kMapFixed)
                           ? mappings_.mapClosed(length)
                           : mappings_.map((flags & kMapFixed) ? at : 0, length);
        if (got && closed && (flags & kMapFixed)) mappings_.protect(got, length, true);
        // The first mappings are the shape of a runtime's whole memory plan --
        // where it puts its heap, how much it reserves, what it commits over
        // what it reserved -- and that plan is what everything afterwards is
        // read against. After that they are noise.
        if (++mmaps_ <= 24) {
            NSLog(@"ios32: mmap #%llu at=%#x len=%u flags=%#x fd=%d -> %#x",
                  (unsigned long long)mmaps_, at, length, flags, fd, got);
        }
        if (!got) {
            // Once, with the arena's state: a runtime that cannot get memory
            // fails several frames later doing something unrelated, and the
            // question is always whether it ran out or asked for the
            // impossible.
            if (mappings_.exhaustions() == 1) {
                NSLog(@"ios32: guest mmap(%#x, %u) failed; %u of %u arena bytes "
                      @"in %zu mappings",
                      at, length, mappings_.used(), mappings_.capacity(),
                      mappings_.liveCount());
            }
            return fail(ENOMEM);
        }
        if (!of_the_file && !(flags & kMapAnon) && fd >= 0) {
            if (!ownFd(static_cast<uint32_t>(fd))) {
                mappings_.unmap(got, length);
                return fail(EBADF);
            }
            // The bytes, not the mapping: a private one, which a write is
            // defined not to leave, or a shared one that could not be the
            // file's pages (see FileMapping). What arrives here is a copy,
            // read in with pread and, when shared, written back by hand.
            //
            // Which means the newest bytes of a region already mapped may live
            // in such a copy and not in the file, so they have to be put back
            // before this one reads it.
            //
            // Only that file's: a guest that keeps five shared mappings of 1 to
            // 4 MB would otherwise write all of them back before every new one.
            flushFileMappings(static_cast<int>(fd));
            if (::pread(static_cast<int>(fd), memory.host(got), length,
                        static_cast<off_t>(offset)) < 0) {
                mappings_.unmap(got, length);
                return fail(errno);
            }
            // A shared writable mapping is one the guest expects the file to
            // hear about. A private or read-only one is not, and stays the
            // snapshot it always was -- there is nothing to put back, and a
            // MAP_PRIVATE mapping written through is defined not to reach the
            // file anyway.
            if ((flags & kMapShared) && (prot & kProtWrite)) {
                FileMapping m;
                m.addr = got;
                m.length = length;
                m.offset = offset;
                // Dup'd, because Realm closes the lock file while the mapping
                // of it is still live and a mapping is defined to outlive the
                // descriptor it was made from.
                m.fd = ::dup(static_cast<int>(fd));
                if (m.fd < 0) {
                    mappings_.unmap(got, length);
                    return fail(errno);
                }
                char named[PATH_MAX] = {};
                if (::fcntl(m.fd, F_GETPATH, named) == 0) m.path = named;
                file_maps_.push_back(std::move(m));
                if (mapWatch()) {
                    NSLog(@"ios32: mapped %u bytes of %s at %#llx -> %#x, shared",
                          length, file_maps_.back().path.c_str(),
                          (unsigned long long)offset, got);
                }
            }
        }
        ret32(cpu, got);
        return true;
    }
    }  // and on into case 199
    case 199: {
    // The break: a dlmalloc built with MORECORE = sbrk, as some engines'
    // kernels are, asks it for the start of its heap in a static initialiser, and
    // with no answer the -1 it reads back puts its first chunk in the null
    // page. Contiguous, because MORECORE_CONTIGUOUS is the default and dlmalloc
    // then assumes the next answer begins where the last ended: a span of the
    // mmap arena set aside on the first call, zeroed as the break reaches it
    // rather than all at once. Past its end the answer is (void *)-1 with
    // ENOMEM, and dlmalloc goes on with mmap as it would on a device that had
    // run out.
    if (sym == "_sbrk") {
        const int32_t incr = static_cast<int32_t>(a.next());
        if (!sbrk_base_) {
            for (uint32_t want = 64u << 20; want >= (4u << 20) && !sbrk_base_; want >>= 1) {
                if (const uint32_t got = mappings_.map(0, want, false)) {
                    sbrk_base_ = sbrk_brk_ = got;
                    sbrk_end_ = got + want;
                }
            }
            if (!sbrk_base_) return fail(ENOMEM);
        }
        const uint32_t was = sbrk_brk_;
        const int64_t next = static_cast<int64_t>(was) + incr;
        if (next < sbrk_base_ || next > sbrk_end_) return fail(ENOMEM);
        if (incr > 0) memset(memory.host(was), 0, static_cast<size_t>(incr));
        sbrk_brk_ = static_cast<uint32_t>(next);
        ret32(cpu, was);
        return true;
    }
    if (sym == "_munmap") {
        uint32_t addr = a.next(), length = a.next();
        // Anything shared under this range goes back to its file first: a
        // munmap is the last moment the bytes exist, and the guest is entitled
        // to find them in the file afterwards.
        releaseFileMappings(addr, length);
        if (!mappings_.unmap(addr, length)) return fail(EINVAL);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 200
    // Protection and advice, both taken and neither acted on. mprotect is
    // answered for any address rather than only the arena's, because a runtime
    // also re-protects memory it did not get from mmap, and telling it that
    // failed makes it give up on a page it could have gone on using.
    //
    // What mprotect says about pages the guest mapped is kept, though, in the
    // one respect GuestMappings keeps anything: no access, or some. A guest
    // that commits part of a reservation this way has opened it, and one that
    // closes a page it mapped has made a guard of it.
    //
    // And one request is refused, as the device refused it: write access to
    // memory that is mapped without it, which is an image's __TEXT and
    // __LINKEDIT. Their maximum protection was r-x and mprotect answered
    // EACCES. A guest can ask in order to be told no -- a routine that patches
    // its own first instruction when the pages let it, and leaves itself alone
    // when they do not -- and a yes here was followed by a store into text
    // that the host does not allow and nothing would lower again. See
    // refusesWrite.
    case 200: {
    if (sym == "_mprotect") {
        const uint32_t addr = a.next(), length = a.next(), prot = a.next();
        if ((prot & 2) && refusesWrite(memory, addr, length)) return fail(EACCES);
        if ((prot & 2) && !mappings_.openFilesToWrites(addr, length)) return fail(EACCES);
        mappings_.protect(addr, length, prot == 0);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_madvise" || sym == "_mlock" ||
        sym == "_munlock") {
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 201

    // ---- directories
    case 201: {
    // A handle is a slot's address; see kDirHandleBase.
    auto ownDir = [&](uint32_t d) {
        const uint32_t i = dirIndex(d);
        return i < dirs_.size() && dirs_[i] != nullptr;
    };
    if (sym == "_opendir") {
        // The directory stat was asked about: see guestSystemPath.
        std::string path = gstr(a.next());
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        DIR* d = ::opendir(path.c_str());
        if (!d) return failWith(errno, 0);
        const uint32_t handle = addDir(d);
        if (!handle) {
            ::closedir(d);
            return failWith(EMFILE, 0);
        }
        ret32(cpu, handle);
        return true;
    }
    // The descriptor behind a directory stream, and a stream over a
    // descriptor the guest already holds.
    if (sym == "_dirfd") {
        const uint32_t d = a.next();
        if (!ownDir(d)) return fail(EBADF);
        const int fd = ::dirfd(dirs_[dirIndex(d)]);
        if (fd < 0) return fail(errno);
        fds_.insert(static_cast<uint32_t>(fd));
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    if (sym == "_fdopendir") {
        const uint32_t fd = a.next();
        if (!ownFd(fd)) return failWith(EBADF, 0);
        DIR* d = ::fdopendir(static_cast<int>(fd));
        if (!d) return failWith(errno, 0);
        const uint32_t handle = addDir(d);
        if (!handle) {
            // The descriptor stays the guest's, as it does when fdopendir
            // fails: only the stream's own memory can be given back, and
            // closedir would take the descriptor with it.
            return failWith(EMFILE, 0);
        }
        ret32(cpu, handle);
        return true;
    }
    if (sym == "_closedir") {
        uint32_t d = a.next();
        if (!ownDir(d)) return fail(EBADF);
        closeDir(dirIndex(d));
        ret32(cpu, 0);
        return true;
    }
    // struct dirent with a 64-bit inode, the only shape 32-bit iOS had: the
    // two eight-byte fields first, then the record and name lengths, the type,
    // and the name itself starting at twenty-one. The record's length is the
    // one HFS wrote (hfsReclen).
    constexpr uint32_t kDirentSize = 1048;
    auto putDirent = [&](uint32_t at, const HfsDirEntry& e) {
        uint8_t* out = memory.host(at);
        memset(out, 0, kDirentSize);
        const size_t namlen = std::min<size_t>(e.name.size(), 1023);
        memory.write<uint64_t>(at, e.ino);
        memory.write<uint64_t>(at + 8, e.seekoff);
        memory.write<uint16_t>(at + 16, hfsReclen(e.name));
        memory.write<uint16_t>(at + 18, static_cast<uint16_t>(namlen));
        memory.write<uint8_t>(at + 20, e.type);
        memory.writeBytes(at + 21, e.name.data(), namlen);
    };
    // The next entry of a stream, in the order the device's volume listed
    // it and named as that volume named it: the host's listing is read whole
    // the first time it is asked, and again after a rewinddir. Null at the
    // end.
    auto nextEntry = [&](uint32_t d) -> const HfsDirEntry* {
        const uint32_t i = dirIndex(d);
        if (dir_lists_.size() <= i) dir_lists_.resize(i + 1);
        DirListing& l = dir_lists_[i];
        if (!l.read) {
            l.entries = hfsListing(dirs_[i]);
            l.next = 0;
            l.read = true;
        }
        return l.next < l.entries.size() ? &l.entries[l.next++] : nullptr;
    };
    if (sym == "_readdir") {
        uint32_t d = a.next();
        if (!ownDir(d)) return failWith(EBADF, 0);
        const HfsDirEntry* e = nextEntry(d);
        if (!e) { ret32(cpu, 0); return true; }
        // One cell, rewritten each call, because the real readdir hands out a
        // pointer into the DIR rather than something its caller owns -- and
        // callers loop on it, so a fresh allocation per entry would leak a
        // kilobyte per file in a directory scan.
        if (!dirent_cell_) dirent_cell_ = heap_.alloc(kDirentSize);
        if (!dirent_cell_) return failWith(ENOMEM, 0);
        putDirent(dirent_cell_, *e);
        ret32(cpu, dirent_cell_);
        return true;
    }
    // (dir, entry, &result): the same entry, into the caller's own, and the
    // end of the directory said by a null result with 0 returned.
    if (sym == "_readdir_r") {
        const uint32_t d = a.next(), entry = a.next(), result = a.next();
        if (!range(result, 4)) return bail(sym.c_str());
        memory.write<uint32_t>(result, 0);
        if (!ownDir(d)) { ret32(cpu, EBADF); return true; }
        errno = 0;
        const HfsDirEntry* e = nextEntry(d);
        if (!e) { ret32(cpu, 0); return true; }
        if (!range(entry, kDirentSize)) return bail(sym.c_str());
        putDirent(entry, *e);
        memory.write<uint32_t>(result, entry);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_rewinddir") {
        uint32_t d = a.next();
        if (ownDir(d)) {
            ::rewinddir(dirs_[dirIndex(d)]);
            if (dirIndex(d) < dir_lists_.size()) dir_lists_[dirIndex(d)] = DirListing{};
        }
        ret32(cpu, 0);
        return true;
    }
    // (fd, buf, nbytes, &base): the system call directory streams were read
    // with before 64-bit inodes, which a runtime with a directory walker of its
    // own calls itself. What comes back is not readdir's struct above but the
    // kernel's own record for this call, from before that change, packed as
    // many whole as fit: d_ino in four bytes, d_reclen in two, d_type and
    // d_namlen in one each, then the name and its NUL padded to four. "." and
    // ".." come first, as they did on the device. A caller built with the
    // 64-bit struct dirent reads these wrongly on a device too, and is answered
    // the same here. The Mac's kernel still answers system call 196 this way,
    // refusals included, which is what this was checked against.
    //
    // Where a call starts is the descriptor's own offset, which is where the
    // kernel keeps it: each call goes on from the last, an lseek moves it, and
    // 0 is the end. It counts entries, and *base is told the one this block
    // began at. The listing is read through a descriptor of this side's, so
    // nothing but the answer here moves the guest's.
    //
    // The kernel writes *base after the block is read and the offset moved,
    // and a base it cannot write is EFAULT all the same: a caller that passes
    // NULL there got -1 on a device, with its buffer filled.
    if (sym == "_getdirentries") {
        const uint32_t fd = a.next(), buf = a.next();
        const int32_t nbytes = static_cast<int32_t>(a.next());
        const uint32_t base = a.next();
        if (!ownFd(fd)) return fail(EBADF);
        const int host_fd = static_cast<int>(fd);
        struct stat st, up;
        if (::fstat(host_fd, &st) != 0) return fail(errno);
        if (!S_ISDIR(st.st_mode) || nbytes < 0) return fail(EINVAL);
        struct Entry {
            std::string name;
            uint64_t ino;
            uint8_t type;
        };
        std::vector<Entry> list;
        list.push_back({".", st.st_ino, DT_DIR});
        list.push_back({"..", ::fstatat(host_fd, "..", &up, 0) == 0 ? up.st_ino : st.st_ino, DT_DIR});
        const int own = ::openat(host_fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        DIR* dir = own >= 0 ? ::fdopendir(own) : nullptr;
        if (!dir) {
            const int e = errno;
            if (own >= 0) ::close(own);
            return fail(e);
        }
        // In the order and under the names the device's volume gave them
        // (hfsListing), as readdir has them.
        for (const HfsDirEntry& e : hfsListing(dir)) {
            // A name too long for d_namlen's one byte is left out rather than
            // cut short into a name that opens nothing.
            if (e.name == "." || e.name == ".." || e.name.size() > 255) continue;
            list.push_back({e.name, e.ino, e.type});
        }
        ::closedir(dir);
        const off_t from = ::lseek(host_fd, 0, SEEK_CUR);
        if (from < 0) return fail(errno);
        std::vector<uint8_t> out;
        size_t next = static_cast<size_t>(from);
        for (; next < list.size(); ++next) {
            const Entry& e = list[next];
            const size_t reclen = 8 + ((e.name.size() + 1 + 3) & ~size_t{3});
            if (out.size() + reclen > static_cast<size_t>(nbytes)) break;
            const size_t at = out.size();
            out.resize(at + reclen, 0);
            // The inode in the four bytes it had. 0 there marks a slot that
            // readers skip, so a host inode that truncates to it is not left so.
            const uint32_t ino = static_cast<uint32_t>(e.ino) ? static_cast<uint32_t>(e.ino) : 1;
            const uint16_t len = static_cast<uint16_t>(reclen);
            memcpy(&out[at], &ino, 4);
            memcpy(&out[at + 4], &len, 2);
            out[at + 6] = e.type;  // DT_* are the same numbers on both sides
            out[at + 7] = static_cast<uint8_t>(e.name.size());
            memcpy(&out[at + 8], e.name.data(), e.name.size());
        }
        // A buffer with room for no record at all is refused: answered 0 it
        // would read as the end of the directory.
        if (out.empty() && next < list.size()) return fail(EINVAL);
        if (!out.empty()) {
            if (!range(buf, out.size())) return fail(EFAULT);
            memory.writeBytes(buf, out.data(), out.size());
        }
        ::lseek(host_fd, static_cast<off_t>(next), SEEK_SET);
        if (!base || !range(base, 4)) return fail(EFAULT);
        memory.write<int32_t>(base, static_cast<int32_t>(from));
        ret32(cpu, static_cast<uint32_t>(out.size()));
        return true;
    }
    }  // and on into case 202

    // ---- dynamic loading
    //
    // The guest is one image and there is nothing else to open, so a handle is
    // a token that only has to come back recognisable. What asks for this is a
    // runtime resolving a native entry point by name; the image it would look
    // in exports none of them -- they were bound when it was compiled -- so
    // saying so is the same answer it got on the device.
    //
    // Opening self answers with RTLD_DEFAULT rather than a token of our own,
    // because the callers compare it. Mono's p/invoke resolver asks the loader
    // for a symbol and, when that fails, falls back to the table the app filled
    // in at startup -- but only if the handle it holds is RTLD_DEFAULT, which
    // is how it recognises "the main program" from a library it opened by name.
    // Every entry point Unity's generated registration hands to that table is
    // reached through this test, and a handle it does not recognise means an
    // app whose own plugin calls cannot be resolved at all.
    //
    // A system framework opened by its path is the other thing asked, and it
    // is a different question: an SDK that does not link a framework it might
    // not find, and loads it to call one function. Chartboost opens
    // SystemConfiguration that way and calls SCNetworkReachabilityCreateWithAddress
    // through what dlsym gave it, unchecked, so with no answer the first ad
    // request goes to guest address 0. A path under /System/Library/ gets a
    // handle of its own, and dlsym on that handle answers any function the host
    // can find by the same name -- with a trap, so the call goes through the
    // bridges the way the import would have, and one nobody answers is an
    // unimplemented import rather than a jump to nothing. RTLD_DEFAULT keeps
    // the narrower rule below, which is what Mono's fallback and an app's own
    // feature probes were written against.
    //
    // And an app's own library, by a path into its bundle: a game's modules, an
    // emulator's cores. See own_libraries.mm.
    case 202: {
    constexpr uint32_t kSelfHandle = 0xFFFFFFFEu;  // RTLD_DEFAULT
    constexpr uint32_t kFrameworkHandle = 0xFFFFFF10u;  // a /System/Library/ path
    constexpr uint32_t kNextHandle = 0xFFFFFFFFu;  // RTLD_NEXT
    auto dlFail = [&](std::string why) {
        setDlError(std::move(why));
        ret32(cpu, 0);
        return true;
    };
    if (sym == "_dlopen") {
        uint32_t path = a.next();
        if (!path) {
            dl_error_.clear();
            ret32(cpu, kSelfHandle);
            return true;
        }
        const std::string opened = gstr(path);
        const uint32_t mode = a.next();
        if (const size_t k = ownLibraryNamed(opened, cpu.lr() & ~1u, interpreter.loaderRef())) {
            constexpr uint32_t kLocal = 0x4, kGlobal = 0x8, kNoLoad = 0x10, kNoDelete = 0x80;
            if ((mode & kNoLoad) && k >= interpreter.loaderRef().firstLater() && !own_libraries_[k].isLoaded())
                return dlFail("image not already loaded");
            dl_error_.clear();
            own_libraries_[k].stays |= (mode & kNoDelete) != 0;
            // Neither word said is RTLD_GLOBAL.
            own_libraries_[k].everyones |= !(mode & kLocal) || (mode & kGlobal);
            openOwnLibrary(k, interpreter, objc);
            ret32(cpu, kOwnLibraryHandle + static_cast<uint32_t>(k));
            return true;
        }
        // And the system's own libraries, which a runtime binds by path the
        // way a framework is: MonoTouch's ObjCRuntime.Selector is a
        // [DllImport("/usr/lib/libobjc.dylib")] of sel_registerName, and Mono
        // stops at launch on "Unable to resolve pinvoke method" when the open
        // fails. What dlsym answers through the handle is still only what the
        // bridge answers.
        if (opened.rfind("/System/Library/", 0) == 0 || opened.rfind("/usr/lib/", 0) == 0) {
            dl_error_.clear();
            ret32(cpu, kFrameworkHandle);
            return true;
        }
        // And one by its leaf name alone, which dyld looks for along its
        // fallback path and finds in /usr/lib. Mono's p/invoke spells a
        // [DllImport("sqlite3")] as libsqlite3.dylib, first beside the app
        // and then bare: refused, SQLite-net throws DllNotFoundException out of
        // its first SQLiteConnection, and the launch goes with it. Only a
        // library the system really has there.
        if (!opened.empty() && opened.find('/') == std::string::npos) {
            const std::string sys = "/usr/lib/" + opened;
            if (_dyld_shared_cache_contains_path(sys.c_str()) ||
                dlopen_preflight(sys.c_str())) {
                dl_error_.clear();
                ret32(cpu, kFrameworkHandle);
                return true;
            }
        }
        return dlFail("dlopen(" + opened + ", " + std::to_string(mode) + "): image not found");
    }
    if (sym == "_dlsym") {
        // kSelfHandle, kFrameworkHandle, an own library's or nothing
        const uint32_t handle = a.next();
        const std::string name = gstr(a.next());
        // What a library of the app's own exports, and of the app's nothing
        // else: every module of a game calls its entry point the same, and what
        // the others are called is not to be found by this one's handle.
        const size_t own = ownLibraryOfHandle(handle);
        if (own) {
            if (const uint32_t at = ownLibraryExport(own, name, interpreter.loaderRef())) {
                dl_error_.clear();
                ret32(cpu, at);
                return true;
            }
        }
        // MTLCreateSystemDefaultDevice, and only it, comes back as a trap.
        //
        // Unity's UnitySelectRenderingAPI decides between its GLES3, GLES2 and
        // Metal renderers like this:
        //
        //     if ([NSBundle bundleWithPath:@".../Metal.framework"] == nil)
        //         return 0;                       // no Metal
        //     [bundle load];
        //     void* h = dlopen(NULL, RTLD_LAZY|RTLD_GLOBAL);
        //     id (*make)(void) = dlsym(h, "MTLCreateSystemDefaultDevice");
        //     return ((*make)() != nil);          // no check on `make`
        //
        // The bundle is real -- the *host* has Metal.framework, so
        // bundleWithPath: answers with it and -load succeeds -- and the call
        // through the result is made whether or not there is one. Answering 0
        // put the guest thread at guest address 0 on the first frame of the
        // launch, before it had chosen a renderer at all.
        //
        // A trap is the answer for the same reason _alcGetProcAddress hands one
        // back: a null that the caller stores and branches to without checking
        // is not a safe way to say no. The trap comes straight back here under
        // the symbol's own name and answers nil, which is the answer -- there is
        // no Metal device for a guest. The whole renderer substitution in this
        // tree is that the guest never names Metal: objc_bridge.mm binds its
        // EAGLContext and CAEAGLLayer to stand-ins, and there are no Metal
        // bindings for a 32-bit guest to reach. A guest that got a device here
        // would be holding an object nothing in this bridge can answer for.
        //
        // Unity's own path from that nil is the one it takes on a device with
        // no Metal GPU: UnitySelectRenderingAPI returns 0 and it goes on to ask
        // EAGLContext for ES 3.0, which is answered -- see Ios32GLContext in
        // gles_bridge.mm.
        if (name == "MTLCreateSystemDefaultDevice") {
            dl_error_.clear();
            ret32(cpu, interpreter.loaderRef().trapForSymbol("_" + name));
            return true;
        }
        // A class by its symbol is the class: the symbol's address is the
        // object itself, not a variable holding it. So before the imported
        // constants below, which would answer with the bind site -- a class
        // the app imports too -- and before the function branches, which
        // would answer with a trap. The same word objc_getClass gives, so the
        // two compare equal. See classSymbolWord.
        if (uint32_t cls = objc.classSymbolWord(name)) {
            dl_error_.clear();
            ret32(cpu, cls);
            return true;
        }
        // A constant this guest already imports comes back at the variable its
        // slot was bound to, which the caller can read through.
        //
        // The Facebook SDK's FBSDKDynamicFrameworkLoader is what asks. It
        // resolves every kSec* the keychain uses by name --
        //
        //     static CFTypeRef* p = dlsym(handle, "kSecClassGenericPassword");
        //     return *p;
        //
        // -- and dereferences the result without checking it, so a null here is
        // a fault at address 0 rather than a path the SDK has.
        //
        // Data symbols only, and only ones the guest's own import table names.
        // Functions still fail, and that is load-bearing: Mono's p/invoke
        // resolver asks the loader for an entry point by name and falls back to
        // the table the app registered at startup *because* the loader says no.
        // A trap handed back for every name would take that fallback away from
        // every plugin call Unity makes. A p/invoke name is never a data import
        // of the guest's, so the two do not meet.
        if (uint32_t at = objc.boundDataSymbolAddress(("_" + name).c_str())) {
            dl_error_.clear();
            ret32(cpu, at);
            return true;
        }
        // And a constant it did not import. The SDK above resolves more names
        // than the app's import table carries -- kSecAttrService is one -- and
        // a bind site it never had cannot be handed back, so a cell is made
        // holding the same thing a bind site would. Only for names the bridge
        // already knows to hold an object -- or, asked through a framework's
        // handle, a name whose variable is read and found to hold one;
        // everything else still fails, which is what Mono's p/invoke fallback
        // depends on.
        if (uint32_t cell = objc.namedObjectCell(name.c_str(),
                                                 handle == kFrameworkHandle || own)) {
            dl_error_.clear();
            ret32(cpu, cell);
            return true;
        }
        // And the guest's own images, which is what dlsym was actually
        // asked about.
        //
        // Corona resolves every plugin it loads by name:
        // Corona::IOSLoader::SymbolLoader spells "luaopen_" .. the module name
        // and hands it to dlsym(RTLD_MAIN_ONLY), and pushes a closure only if
        // something comes back. A Corona app exports those -- _luaopen_network
        // among them -- in its own export trie, and with nowhere on this side
        // to look them up `require "network"` fails: the main chunk dies part
        // way through, every frame after it throws, and Corona abandons the
        // frame before it renders -- a black screen, for ever.
        //
        // The failure was silent, which is what made it expensive to find:
        // dlFail says nothing, so the log never named the symbol.
        //
        // The main image first, because RTLD_MAIN_ONLY is what a runtime
        // resolving its own entry points passes, and images() puts the
        // executable at the front. The trie spells a name with the linker's
        // leading underscore and dlsym is asked without it. The thumb bit
        // is already in the address the trie carries.
        //
        // After the answers above, so a constant the bridge knows still wins.
        // Mono's p/invoke fallback is unaffected: across every staged app, the
        // executables' tries hold only __mh_execute_header and C++ weak
        // definitions -- no plain C name a runtime asks for.
        //
        // An image from before the trie publishes its symbol table instead
        // (see MachO::exports), which is every external it defines -- a guest
        // that links FMOD exports FMOD's 669 -- and that is what dyld's classic
        // loader searched too. A p/invoke name found there is the function the
        // app's own table would have named. ShiVa 3D is the runtime that needs
        // it: a game built on it finds each compiled AI model by dlsym on
        // itself.
        //
        // Except for RTLD_NEXT, which asks for the definition *after* the
        // caller's own: a library that wraps a framework function under the
        // function's own name finds the original this way. Everyplay does,
        // for AUGraphStart and a dozen audio calls -- and handed its own
        // wrapper, it calls itself until the stack runs out. So the images up
        // to and including the one the call came from are passed over, and what
        // is left is the framework's, which is the trap below.
        const bool next = handle == kNextHandle;
        const uint32_t caller = cpu.lr() & ~1u;
        bool past_caller = !next;
        size_t place = 0;
        for (const auto& [img, slide] : interpreter.loaderRef().images()) {
            const bool seen = ownLibraryIsSeen(place++, interpreter.loaderRef());
            if (!past_caller) {
                const ImageSegment* seg = img->segments();
                for (uint32_t k = 0; k < img->segmentCount(); ++k) {
                    const uint64_t lo = uint64_t(seg[k].vmaddr) + slide;
                    if (seg[k].vmsize && caller >= lo && caller < lo + seg[k].vmsize) past_caller = true;
                }
                continue;
            }
            const uint32_t n = img->exportCount();
            if (!n || !seen || own) continue;
            const ImageExport* e = img->exports();
            for (uint32_t i = 0; i < n; ++i) {
                const std::string_view sym = img->str(e[i].sym_off);
                if (sym.size() > 1 && sym[0] == '_' && sym.substr(1) == name) {
                    dl_error_.clear();
                    ret32(cpu, e[i].addr + slide);
                    return true;
                }
            }
        }
        // And any other variable that an import of the name would have been
        // bound to: a type of dispatch source, CGRectZero, environ, the page
        // size.
        if (const uint32_t at = objc.variableNamed(name)) {
            dl_error_.clear();
            ret32(cpu, at);
            return true;
        }
        // And a function this side answers, as a trap under its own name,
        // which comes straight back here as if the guest had imported it.
        //
        // The Facebook SDK resolves the keychain's functions the same way it
        // resolves the constants above -- SecItemCopyMatching through dlsym,
        // into a static it then calls through unchecked -- so null here puts
        // the launch at guest address 0 inside
        // application:didFinishLaunchingWithOptions:. Only names a bridge
        // really answers: every one of them has a row in an entry table or a
        // generated bridge, and none is a name an app registers for Mono's
        // p/invoke fallback, which still sees a no for everything else.
        //
        // Whether the table has the name, and not which case it enters at: a
        // row that enters at the top has section 0, which read as no row. The
        // compiler's arithmetic helpers are such rows, and an app that binds
        // its own imports through dlsym was told ___udivdi3 does not exist,
        // stored the null in its lazy pointer and called it.
        const std::string under = "_" + name;
        if (ObjCBridge::answersByName(under) || LibcBridge::answersByName(under) ||
            gen::lookup(under)) {
            dl_error_.clear();
            ret32(cpu, interpreter.loaderRef().trapForSymbol(under));
            return true;
        }
        // A framework the guest opened by path: any function the host has.
        //
        // And a GL entry point by any handle, because on a device OpenGLES is
        // loaded into every GL app and RTLD_DEFAULT finds what it exports.
        // Unity 5 fills its GLES function table from dlopen(NULL) and calls
        // through it unchecked: answered null, it goes to guest address 0
        // asking glGetString for GL_EXTENSIONS, the first thing its renderer
        // does. Only `gl` and a capital, which no app's own C function and no
        // feature probe is named like, and only what the host's OpenGLES really
        // has.
        const bool gl_name = name.size() > 2 && name.compare(0, 2, "gl") == 0 &&
                             isupper(static_cast<unsigned char>(name[2]));
        // And the audio families the bridges answer, for the same reason and
        // on the same terms. FMOD resolves AudioToolbox through dlsym as Unity
        // resolves GLES: told AudioQueueNewOutput, AudioOutputUnitStart and the
        // rest do not exist, startUnity goes to address zero. OpenAL's alGen...
        // and alc... are the other half of a sound engine of the era, and
        // answered the same way.
        static const char* const kAudioFamilies[] = {
            "AudioQueue", "AudioOutputUnit", "AudioUnit", "AudioComponent",
            "AudioSession", "AudioFile", "ExtAudioFile", "AudioServices",
            "AudioConverter", "AUGraph",
        };
        bool audio_name = false;
        for (const char* f : kAudioFamilies) {
            audio_name = audio_name || name.compare(0, strlen(f), f) == 0;
        }
        audio_name = audio_name ||
                     (name.size() > 2 && name[0] == 'a' && name[1] == 'l' &&
                      (isupper(static_cast<unsigned char>(name[2])) ||
                       (name.size() > 3 && name[2] == 'c' &&
                        isupper(static_cast<unsigned char>(name[3])))));
        if ((handle == kFrameworkHandle || own || gl_name || audio_name) &&
            ::dlsym(RTLD_DEFAULT, name.c_str())) {
            dl_error_.clear();
            ret32(cpu, interpreter.loaderRef().trapForSymbol(under));
            return true;
        }
        // In dyld's words, which name the handle.
        char by[24];
        snprintf(by, sizeof by, "%#x", handle);
        return dlFail(std::string("dlsym(") + (handle == kSelfHandle ? "RTLD_DEFAULT" : next ? "RTLD_NEXT" : by) + ", " +
                      name + "): symbol not found");
    }
    }  // and on into case 203
    // And the trap above, arriving. Nil, said once, because a guest that asks
    // is choosing a renderer and the choice is worth seeing in the log.
    case 203: {
    if (sym == "_MTLCreateSystemDefaultDevice") {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: the guest asked for a Metal device; there is none for a "
                   "32-bit guest, and it is told so");
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 204
    case 204: {
    if (sym == "_dlclose") {
        const uint32_t handle = a.next();
        if (!handle) {
            setDlError("invalid handle passed to dlclose()");
            ret32(cpu, static_cast<uint32_t>(-1));
            return true;
        }
        if (const size_t own = ownLibraryOfHandle(handle)) closeOwnLibrary(own, interpreter, objc);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 205
    case 205: {
    if (sym == "_dlerror") {
        ret32(cpu, dl_error_.empty() ? 0 : dl_error_cell_);
        dl_error_.clear();
        return true;
    }
    }  // and on into case 206

    // ---- Mach semaphores
    //
    // Counts rather than host semaphores, for the same reason the condition
    // variables are generation numbers: a guest thread waits by parking on its
    // trap and re-entering it, and the main context must never block inside a
    // shim. A wait that cannot be satisfied parks and is re-entered, as every
    // other kind of sleep is.
    // ---- the Mach side of a runtime's own housekeeping
    //
    // There is one task, and by default, as far as anything outside can tell,
    // one thread: a collector that asks for the list to suspend the others is
    // given a list of one and finds nothing in it but itself, which keeps it
    // from suspending a thread this side cannot stop and waiting for a reply
    // that cannot come. Where Mach threads are honest -- per app, or
    // IOS32_MACHTHREADS=1 -- every context is listed and suspended for real;
    // see machThreadsHonest.
    case 206: {
    constexpr uint32_t kTaskPort = 1, kThreadPort = 2, kHostPort = 3;
    constexpr uint32_t kKernSuccess = 0, kKernInvalidArgument = 4, kKernFailure = 5;
    // An exception message names the task and the thread by these.
    static_assert(kTaskPort == MachExceptions::kTaskName &&
                  kThreadPort == MachExceptions::kOneThreadName);
    if (sym == "_mach_host_self") { ret32(cpu, kHostPort); return true; }
    // The context running now, and not a constant. See machThreadSelf, and
    // machThreadsHonest for why the constant is still the default.
    if (sym == "_mach_thread_self") {
        ret32(cpu, machThreadsHonest() ? objc.machThreadSelf() : kThreadPort);
        return true;
    }
    if (sym == "_mach_port_deallocate" || sym == "_mach_port_destroy" ||
        sym == "_thread_abort_safely") {
        ret32(cpu, kKernSuccess);
        return true;
    }
    // A real stop, because the read that follows it is only truthful if the
    // thread is actually still. See ObjCBridge::machThreadSuspend.
    //
    // KERN_SUCCESS either way, and thread_get_state is where the difference
    // shows: a context that could not be brought to a safe point is refused
    // there rather than answered with registers that are moving.
    if (sym == "_thread_suspend") {
        if (machThreadsHonest()) objc.machThreadSuspend(a.next());
        ret32(cpu, kKernSuccess);
        return true;
    }
    if (sym == "_thread_resume") {
        if (machThreadsHonest()) objc.machThreadResume(a.next());
        ret32(cpu, kKernSuccess);
        return true;
    }
    if (sym == "_host_page_size") {
        a.next();
        uint32_t out = a.next();
        if (!range(out, 4)) return bail(sym.c_str());
        memory.write<uint32_t>(out, 4096);
        ret32(cpu, kKernSuccess);
        return true;
    }
    if (sym == "_task_threads") {
        a.next();
        uint32_t list = a.next(), count = a.next();
        if (!range(list, 4) || !range(count, 4)) return bail(sym.c_str());
        // Every context, in the scheme _mach_thread_self answers in. The one
        // constant port is the same lie from the other side -- a collector
        // walking the list finds one thread that matches nothing it has
        // registered -- and it is still the default; see machThreadsHonest.
        const std::vector<uint32_t> ports =
            machThreadsHonest() ? objc.machThreadPorts()
                                : std::vector<uint32_t>{kThreadPort};
        // Out-of-line, as the real one is: the caller is given memory it did
        // not allocate and hands it back with vm_deallocate.
        const uint32_t bytes = static_cast<uint32_t>(ports.size() * 4);
        uint32_t array = heap_.alloc(bytes ? bytes : 4);
        if (!array) return failWith(ENOMEM, kKernInvalidArgument);
        for (size_t i = 0; i < ports.size(); ++i) {
            memory.write<uint32_t>(array + static_cast<uint32_t>(i * 4), ports[i]);
        }
        memory.write<uint32_t>(list, array);
        memory.write<uint32_t>(count, static_cast<uint32_t>(ports.size()));

        objc.countMachList();
        ret32(cpu, kKernSuccess);
        return true;
    }
    if (sym == "_vm_deallocate") {
        a.next();
        uint32_t addr = a.next(), size = a.next();
        // Two arenas can be behind one of these. task_threads above hands its
        // thread array out of the malloc heap, because it is a few bytes;
        // vm_allocate below hands whole pages out of the mmap arena, because
        // that is what pages are. The address says which, and offering a page
        // from the arena to the malloc heap only ever counted a stray free.
        if (mappings_.owns(addr)) mappings_.unmap(addr, size);
        else heap_.free(addr);
        ret32(cpu, kKernSuccess);
        return true;
    }
    // The registers of a context that is parked, and nothing else.
    //
    // Answering every thread was tried and it is worse than refusing every
    // thread. thread_get_state is the last part of a suspend-the-world
    // protocol, and a collector told the registers of a thread that is still
    // running scans a stack that is moving under it: a guest can stop on its
    // loading banner and stay there when this answers regardless.
    //
    // Parked is the case that needs none of that, and the parts of the
    // protocol before this one are what put a context there: thread_info says
    // whether it is stopped already and thread_suspend stops it, both above.
    // A context sitting at a park, or on a condition variable, a semaphore or
    // a sleep, has stopped at a trap; its registers are the ones it stopped
    // with and they do not move while they are read. The collector gets a
    // stack pointer that is true, and the thread it is about is already still.
    //
    // The caller is refused as well, and deliberately: a collector uses its
    // own stack pointer for its own thread and does not ask. One that does ask
    // is asking about a thread that is executing, which is the case above.
    //
    // ARM_THREAD_STATE and ARM_THREAD_STATE32 name the same seventeen words on
    // a 32-bit guest: r0-r12, sp, lr, pc, cpsr. Any other flavour -- the VFP
    // and exception states among them -- is refused, because this side has no
    // honest answer for those either.
    //
    // And a thread stopped in an exception the guest's own port was sent,
    // which is the other state that stands still: its registers are the ones
    // it faulted with, kept beside the exception until the reply, and the
    // handler that received the message is entitled to all of them -- the
    // exception state first, because the fault address is in it and is how a
    // handler tells its own guard from anybody else's fault. Whatever the
    // switch says, since the name in the message is the bridge's own and the
    // thread it names is not going anywhere. See MachExceptions.
    //
    // The same seventeen words, and since iOS 8 not always in the same place.
    // Flavour 1 was renamed ARM_UNIFIED_THREAD_STATE when the 64-bit state
    // arrived: a caller that says it has room for the whole of
    // arm_unified_thread_state_t -- a count of ARM_UNIFIED_THREAD_STATE_COUNT,
    // seventy words -- is answered in that form, a header of two words that
    // says which state follows (ARM_THREAD_STATE32, seventeen words) and the
    // registers after it, and its count comes back seventy. The kernel decides
    // by the count and by nothing else: not by what the caller was linked
    // against, and a caller that asks with seventeen is answered as before.
    // Exactly seventy, which is the 32-bit kernel's rule (the arm64 one says
    // "seventy or more"): the two agree about every count a caller that knows
    // the form passes, and a caller from before the form that hands over a
    // larger buffer -- THREAD_STATE_MAX was 144 words then -- still reads its
    // registers from the front, as it did on the device it was written for.
    //
    // The 32-bit kernels of iOS 7 did not answer so, and a collector that
    // knows both forms asks which it is standing on before it reads: the
    // processor's type, or a CoreFoundation of iOS 8 or later. The
    // CoreFoundation a guest sees here is the host's, so the answer to that
    // question is always "8 or later" and the form has to be that one's. A
    // Boehm collector that was answered the bare registers read the stopped
    // thread's r0 as the header's flavour, and its answer to anything but 9 is
    // ABORT("unified_state flavor should be ARM_THREAD_STATE32") -- in the
    // middle of the first collection, on the thread that holds the allocator's
    // lock. IOS32_THREAD_STATE_UNIFIED=0 answers the bare seventeen whatever
    // the count, and takes them the same way in thread_set_state.
    if (sym == "_thread_get_state") {
        const uint32_t port = a.next();
        const uint32_t flavour = a.next();
        const uint32_t out = a.next();
        const uint32_t count_at = a.next();
        constexpr uint32_t kArmThreadState = 1, kArmThreadState32 = 9;
        constexpr uint32_t kWords = 17, kUnifiedWords = 70;
        constexpr uint32_t kArmExceptionState = 3, kExceptionWords = 3;
        static const bool unified_on = [] {
            const char* v = getenv("IOS32_THREAD_STATE_UNIFIED");
            return !(v && v[0] == '0');
        }();
        const uint32_t room = range(count_at, 4) ? memory.read<uint32_t>(count_at) : 0;
        const bool unified =
            unified_on && flavour == kArmThreadState && room == kUnifiedWords;
        const uint32_t state_words = unified ? kUnifiedWords : kWords;
        // The one place the registers are written, for a thread stopped in an
        // exception and for a parked one: the form is the question's, not the
        // thread's. The caller has checked that `out` holds state_words.
        auto writeState = [&](const uint32_t* r, uint32_t cpsr) {
            uint32_t at = out;
            if (unified) {
                for (uint32_t i = 0; i < kUnifiedWords; ++i) memory.write<uint32_t>(out + i * 4, 0);
                memory.write<uint32_t>(out + 0, kArmThreadState32);
                memory.write<uint32_t>(out + 4, kWords);
                at = out + 8;
            }
            for (uint32_t i = 0; i < 16; ++i) memory.write<uint32_t>(at + i * 4, r[i]);
            memory.write<uint32_t>(at + 16 * 4, cpsr);
            memory.write<uint32_t>(count_at, state_words);
        };
        MachExceptions::Registers stopped;
        uint32_t far = 0;
        bool wrote = false;
        if (mach_exceptions_.stopped(port, &stopped, &far, &wrote) &&
            (flavour == kArmThreadState || flavour == kArmThreadState32 ||
             flavour == kArmExceptionState)) {
            const uint32_t words = flavour == kArmExceptionState ? kExceptionWords : state_words;
            if (!range(count_at, 4) || !range(out, words * 4) ||
                memory.read<uint32_t>(count_at) < words) {
                ret32(cpu, kKernInvalidArgument);
                return true;
            }
            if (flavour == kArmExceptionState) {
                // exception, fsr, far. The fault address is the one a handler
                // reads; the other two say what kind of fault put it there --
                // a data abort, and in the status register a permission fault
                // on a page, with the bit that says the access was a write.
                constexpr uint32_t kDataAbort = 4, kPagePermission = 0x0F, kWriteNotRead = 1u << 11;
                memory.write<uint32_t>(out + 0, kDataAbort);
                memory.write<uint32_t>(out + 4, kPagePermission | (wrote ? kWriteNotRead : 0));
                memory.write<uint32_t>(out + 8, far);
                memory.write<uint32_t>(count_at, words);
            } else {
                // The instruction set it faulted in, this time, and not the
                // one most images are built in: a handler that is about to
                // move the pc hands this word back with it.
                writeState(stopped.r,
                           (stopped.n ? 1u << 31 : 0) | (stopped.z ? 1u << 30 : 0) |
                               (stopped.c ? 1u << 29 : 0) | (stopped.v ? 1u << 28 : 0) |
                               (stopped.thumb ? 1u << 5 : 0) | 0x10u);
            }
            ret32(cpu, kKernSuccess);
            return true;
        }
        const CpuState* c =
            machThreadsHonest() &&
                    (flavour == kArmThreadState || flavour == kArmThreadState32)
                ? objc.machThreadRegisters(port)
                : nullptr;
        if (!c || !range(count_at, 4) || !range(out, state_words * 4) || room < kWords) {
            // Said, because which shape the question had decides whether there
            // was a truthful answer and no other line reports it.
            static uint32_t said = 0;
            if (++said <= 8) {
                const ObjCBridge::MachThreadPort d =
                    objc.describeMachThreadPort(port);
                NSLog(@"ios32: thread_get_state refused for port %#x: %s%s%s, "
                      @"%u stop(s) asked for, %u context(s) alive",
                      port,
                      !d.names_a_context ? "names no context"
                      : d.is_the_main   ? "names the main context"
                                        : "names a context",
                      d.names_a_context && d.is_the_caller ? ", the caller" : "",
                      d.names_a_context ? (d.running ? ", running" : ", parked")
                                        : "",
                      d.suspends, d.contexts);
            }
            objc.countMachRead(false);
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        objc.countMachRead(true);
        // The flags in their architectural places, and the mode bits that say
        // a thread running ordinary code in Thumb -- which is what every one
        // of these images is built as.
        const uint32_t cpsr = (c->n ? 1u << 31 : 0) | (c->z ? 1u << 30 : 0) |
                              (c->c ? 1u << 29 : 0) | (c->v ? 1u << 28 : 0) |
                              (1u << 5) | 0x10u;
        writeState(c->r, cpsr);
        ret32(cpu, kKernSuccess);
        return true;
    }
    // The other direction, under the same rule: a context that is parked has
    // registers that stand still, and they are the ones it resumes with --
    // which is what a runtime that sets a stopped thread's pc to run
    // something on it is asking for. Anything else is refused as get is.
    //
    // A thread stopped in an exception is the case this was always for: the
    // handler writes where it is to go on, and the reply lets it go there.
    //
    // In the form thread_get_state answered in: a count of seventy with
    // flavour 1 is the unified state, the registers eight bytes in behind the
    // header, which is what a caller that read that form and changed a word
    // of it hands back. A header that says the 64-bit state is refused, since
    // no thread here has one; any other is read as the 32-bit state, which is
    // how the kernel reads it.
    if (sym == "_thread_set_state") {
        const uint32_t port = a.next(), flavour = a.next(), given = a.next(), count = a.next();
        constexpr uint32_t kArmThreadState = 1, kArmThreadState32 = 9, kWords = 17;
        constexpr uint32_t kUnifiedWords = 70, kArmThreadState64 = 6;
        static const bool unified_on = [] {
            const char* v = getenv("IOS32_THREAD_STATE_UNIFIED");
            return !(v && v[0] == '0');
        }();
        const bool unified =
            unified_on && flavour == kArmThreadState && count == kUnifiedWords;
        if (unified && (!range(given, 8) || memory.read<uint32_t>(given) == kArmThreadState64)) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        const uint32_t in = unified ? given + 8 : given;
        if ((flavour == kArmThreadState || flavour == kArmThreadState32) &&
            mach_exceptions_.stopped(port, nullptr, nullptr, nullptr)) {
            if (count < kWords || !range(in, kWords * 4)) {
                ret32(cpu, kKernInvalidArgument);
                return true;
            }
            MachExceptions::Registers next;
            for (uint32_t i = 0; i < 16; ++i) next.r[i] = memory.read<uint32_t>(in + i * 4);
            const uint32_t cpsr = memory.read<uint32_t>(in + 16 * 4);
            next.n = (cpsr >> 31) & 1;
            next.z = (cpsr >> 30) & 1;
            next.c = (cpsr >> 29) & 1;
            next.v = (cpsr >> 28) & 1;
            // The T bit, or bit 0 of a pc that was written the way a function
            // pointer is: either says Thumb, and the pc itself is even.
            next.thumb = ((cpsr >> 5) & 1) || (next.r[15] & 1);
            next.r[15] &= ~1u;
            ret32(cpu, mach_exceptions_.setStopped(port, next) ? kKernSuccess
                                                               : kKernInvalidArgument);
            return true;
        }
        CpuState* c = machThreadsHonest() &&
                              (flavour == kArmThreadState || flavour == kArmThreadState32)
                          ? const_cast<CpuState*>(objc.machThreadRegisters(port))
                          : nullptr;
        if (!c || count < kWords || !range(in, kWords * 4)) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        for (uint32_t i = 0; i < 16; ++i) c->r[i] = memory.read<uint32_t>(in + i * 4);
        c->r[15] &= ~1u;
        const uint32_t cpsr = memory.read<uint32_t>(in + 16 * 4);
        c->n = (cpsr >> 31) & 1;
        c->z = (cpsr >> 30) & 1;
        c->c = (cpsr >> 29) & 1;
        c->v = (cpsr >> 28) & 1;
        ret32(cpu, kKernSuccess);
        return true;
    }
    // A scheduling hint -- affinity, time constraints, precedence -- about a
    // thread whose scheduling is the pump's. Taken, and nothing changes.
    if (sym == "_thread_policy_set") {
        ret32(cpu, kKernSuccess);
        return true;
    }
    // (thread, flavor, info, &count, &get_default): the same hints read back,
    // and there are none -- the defaults, said as such, with nothing written
    // past what the caller said it had room for. A guest may ask for its
    // threads' time-constraint policy before it sets one.
    if (sym == "_thread_policy_get") {
        a.next();
        a.next();
        const uint32_t info = a.next(), count = a.next(), get_default = a.next();
        if (count && range(count, 4)) {
            const uint32_t n = memory.read<uint32_t>(count);
            if (info && n && n <= 64 && range(info, 4ull * n))
                memset(memory.host(info), 0, 4ull * n);
        }
        if (get_default && range(get_default, 4)) memory.write<uint32_t>(get_default, 1);
        ret32(cpu, kKernSuccess);
        return true;
    }
    // The task is this one, and its pid is this process's.
    if (sym == "_pid_for_task") {
        const uint32_t task = a.next(), out = a.next();
        if (!range(out, 4)) return bail(sym.c_str());
        memory.write<uint32_t>(out, static_cast<uint32_t>(getpid()));
        ret32(cpu, task ? kKernSuccess : kKernFailure);
        return true;
    }
    // (task, address, size, &data, &count): a copy of this task's own memory
    // in a buffer of its own, which is what a crash reporter reads through to
    // touch an address that may not be mapped without faulting on it. One
    // that is not mapped is KERN_INVALID_ADDRESS, the answer it is guarding
    // against.
    if (sym == "_vm_read") {
        a.next();  // the task, which is this one
        const uint32_t addr = a.next(), size = a.next(), data = a.next(), count = a.next();
        constexpr uint32_t kKernInvalidAddress = 1;
        if (!range(data, 4) || !range(count, 4)) return bail(sym.c_str());
        if (!size || memory.regionEnd(addr) < static_cast<uint64_t>(addr) + size) {
            ret32(cpu, kKernInvalidAddress);
            return true;
        }
        const uint32_t copy = heap_.alloc(size);
        if (!copy) {
            ret32(cpu, kKernFailure);
            return true;
        }
        memcpy(memory.host(copy), memory.host(addr), size);
        memory.write<uint32_t>(data, copy);
        memory.write<uint32_t>(count, size);
        ret32(cpu, kKernSuccess);
        return true;
    }
    // Where this task's memory is, which for the guest is its own regions:
    // the first that ends past the address asked about, its start and size
    // written back, and its protections in the info. A crash reporter walks
    // its own address space this way to know which pointers it may follow.
    // (task, &address, &size, &depth, info, &count) for the recursing forms,
    // (task, &address, &size, flavor, info, &count, &object) for the others.
    if (sym == "_vm_region_recurse" || sym == "_vm_region_recurse_64" ||
        sym == "_vm_region" || sym == "_vm_region_64") {
        const bool recurse = sym.compare(0, 18, "_vm_region_recurse") == 0;
        a.next();  // the task, which is this one
        const uint32_t addr_p = a.next(), size_p = a.next();
        const uint32_t depth_or_flavor = a.next();
        const uint32_t info = a.next(), count_p = a.next();
        const uint32_t object_p = recurse ? 0 : a.next();
        constexpr uint32_t kKernInvalidAddress = 1;
        if (!range(addr_p, 4) || !range(size_p, 4) || !range(count_p, 4))
            return bail(sym.c_str());
        (void)depth_or_flavor;
        const uint32_t want = memory.read<uint32_t>(addr_p);
        // The page under the caller's stack is a guard: a region of its own
        // with no access. Every thread's stack had one on the device, and a
        // runtime that wants the low end of a stack it did not make finds it
        // by walking down a page at a time from pthread_get_stackaddr_np until
        // vm_region says a page cannot be read. Here the stacks are one mapped
        // run -- the threads' slots directly under the main context's -- so
        // the walk never met such a page, went on to the bottom of the address
        // space, and was told KERN_INVALID_ADDRESS past the last region, which
        // such a runtime takes for a reason to abort. The guard is the
        // caller's own, by the stack it is standing on: a fixed one would sit
        // in the middle of another thread's stack. Nothing is closed for it;
        // the page is said to be one, as pthread_get_stacksize_np says where
        // the stack ends.
        {
            constexpr uint32_t kGuardSize = 4096;
            uint32_t low = 0, top = 0;
            objc.guestStackBounds(cpu.sp(), &low, &top);
            if (low >= kGuardSize && want - (low - kGuardSize) < kGuardSize) {
                memory.write<uint32_t>(addr_p, low - kGuardSize);
                memory.write<uint32_t>(size_p, kGuardSize);
                const uint32_t words = std::min<uint32_t>(memory.read<uint32_t>(count_p), 32);
                if (words && range(info, words * 4)) {
                    memset(memory.host(info), 0, words * 4);
                    // protection none; max_protection everything, as a
                    // guard a thread's stack was allocated with has.
                    if (words > 1) memory.write<uint32_t>(info + 4, 7);
                }
                if (object_p && range(object_p, 4)) memory.write<uint32_t>(object_p, 0);
                ret32(cpu, kKernSuccess);
                return true;
            }
        }
        // The list is a copy, and what is found in it is pointed at below.
        const std::vector<GuestMemory::Region> listed = memory.regions();
        const GuestMemory::Region* found = nullptr;
        for (const auto& r : listed) {
            if (static_cast<uint64_t>(r.addr) + r.size <= want) continue;
            if (!found || r.addr < found->addr) found = &r;
        }
        if (!found) {
            ret32(cpu, kKernInvalidAddress);
            return true;
        }
        memory.write<uint32_t>(addr_p, found->addr);
        memory.write<uint32_t>(size_p, found->size);
        const uint32_t words = std::min<uint32_t>(memory.read<uint32_t>(count_p), 32);
        if (words && range(info, words * 4)) {
            memset(memory.host(info), 0, words * 4);
            const uint32_t prot = static_cast<uint32_t>(found->prot) & 7;
            memory.write<uint32_t>(info, prot);  // protection
            if (words > 1) memory.write<uint32_t>(info + 4, prot);  // max_protection
        }
        if (object_p && range(object_p, 4)) memory.write<uint32_t>(object_p, 0);
        ret32(cpu, kKernSuccess);
        return true;
    }
    // The reply port a MIG stub sends its request with. Every send here goes
    // nowhere (see mach_msg below), so the port only has to be a name that is
    // not MACH_PORT_NULL; the same one for every thread, and nothing to give
    // back.
    if (sym == "_mig_get_reply_port") {
        constexpr uint32_t kMigReplyPort = 0x1A03;
        ret32(cpu, kMigReplyPort);
        return true;
    }
    if (sym == "_mig_put_reply_port" || sym == "_mig_dealloc_reply_port") {
        ret32(cpu, 0);
        return true;
    }
    // Whether a thread is already stopped, which is the first question a
    // stop-the-world asks and the only field of this any of these apps reads.
    //
    // It was refused, and the refusal is fatal. Boehm's GC_suspend_thread_list
    // asks thread_info for THREAD_BASIC_INFO and reads one word of the answer,
    // suspend_count: zero means "stop it", non-zero means "somebody else
    // already did". A thread it cannot ask about is recorded as already
    // suspended and *skipped* -- so the refusal did not make the collector
    // careful, it made it stop nothing at all. Then GC_push_all_stacks asked
    // for the registers of a thread this side had never been told to stop,
    // thread_get_state refused those too, and the guest's own answer to that is
    // ABORT("thread_get_state failed"). The thread that aborts can hold a mutex
    // the engine's main loop polls, and what is seen then is a splash screen:
    // Unity waiting for a worker that has aborted.
    //
    // Run state is answered the way this side already describes a context to
    // thread_get_state, and the timings are zero because they are not kept.
    // Nothing reads them: cpu_usage and sleep_time exist here so that the
    // struct is the length its caller was promised.
    if (sym == "_thread_info") {
        const uint32_t port = a.next();
        const uint32_t flavour = a.next();
        const uint32_t out = a.next();
        const uint32_t count_at = a.next();
        constexpr uint32_t kThreadBasicInfo = 3, kWords = 10;
        constexpr uint32_t kRunning = 1, kStopped = 2, kWaiting = 3;
        const ObjCBridge::MachThreadPort d =
            machThreadsHonest() ? objc.describeMachThreadPort(port)
                                : ObjCBridge::MachThreadPort{};
        if (!d.names_a_context || flavour != kThreadBasicInfo ||
            !range(count_at, 4) || !range(out, kWords * 4) ||
            memory.read<uint32_t>(count_at) < kWords) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        objc.countMachAsk();
        const uint32_t basic[kWords] = {
            0, 0,                                  // user_time
            0, 0,                                  // system_time
            0,                                     // cpu_usage
            1,                                     // policy: POLICY_TIMESHARE
            d.suspends ? kStopped : (d.running ? kRunning : kWaiting),
            0,                                     // flags
            d.suspends,                            // suspend_count
            0,                                     // sleep_time
        };
        for (uint32_t i = 0; i < kWords; ++i) {
            memory.write<uint32_t>(out + i * 4, basic[i]);
        }
        memory.write<uint32_t>(count_at, kWords);
        ret32(cpu, kKernSuccess);
        return true;
    }

    // ---- pages, asked for by their Mach names
    //
    // vm_allocate is the guest asking for pages, which is what GuestMappings
    // is: an arena of whole pages, zeroed at every hand-out, that honours a
    // fixed placement inside itself. So these are the same call mmap already
    // makes and are answered out of the same arena, which is also what makes
    // vm_deallocate above able to tell one caller's memory from the other's.
    //
    // A range this side cannot cover answers KERN_NO_SPACE rather than
    // trapping: running out of address space is a thing a device does, and
    // every caller of vm_allocate checks.
    constexpr uint32_t kKernInvalidAddress = 1, kKernNoSpace = 3;
    constexpr uint32_t kVmFlagsAnywhere = 0x0001;
    if (sym == "_vm_allocate" || sym == "_vm_map") {
        const bool mapping = sym == "_vm_map";
        a.next();  // the task, which is only ever this one
        uint32_t out = a.next();
        uint32_t size = a.next();
        uint32_t mask = mapping ? a.next() : 0;
        uint32_t flags = a.next();
        uint32_t object = mapping ? a.next() : 0;
        if (!out || !range(out, 4)) return bail(sym.c_str());
        // vm_map over a memory object is one process mapping another's pages,
        // or its own twice. Nothing here can name memory that way -- see
        // mach_make_memory_entry_64 below, which is how such a name is got and
        // which refuses for the same reason -- so a request carrying one is
        // refused rather than quietly answered with private pages, which would
        // give the caller two mappings that do not share.
        if (object) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        const uint32_t at =
            (flags & kVmFlagsAnywhere) ? 0 : memory.read<uint32_t>(out);
        // A span of whole host pages is placed on a host page, so that it can
        // be shared with another range later: vm_remap with copy FALSE is only
        // possible here in the host's pages, and the ring buffer that asks
        // for it allocates twice its length, gives the upper half back and
        // maps the lower half there. On a 4 KiB arena that upper half began
        // mid-way through a 16 KiB host page and could not be shared. See
        // vm_remap.
        const uint32_t host_page = static_cast<uint32_t>(memory.hostPageSize());
        if (!at && !mask && host_page > GuestMappings::kPageSize && size >= host_page &&
            size % host_page == 0)
            mask = host_page - 1;
        // The mask is an alignment stricter than a page, and the arena hands
        // out page-aligned spans and nothing finer -- so the span is made
        // that much longer and its head and tail given back, which is what
        // mono_valloc_aligned does with mmap by hand and what the arena's
        // partial unmap is for. It used to be refused, and WebKit's
        // PageAllocationAligned asks for every GC block this way: Titanium's
        // TiCore wants 16 KB at 16 KB, and told no it CRASH()es at 0xbbadbeef
        // before main has finished. Only where the placement is the arena's to
        // choose; a fixed address carries its own alignment.
        const uint64_t align = static_cast<uint64_t>(mask) + 1;
        if (mask & ~(GuestMappings::kPageSize - 1)) {
            if (at || (align & mask) || size == 0 ||
                static_cast<uint64_t>(size) + align > 0x40000000u) {
                ret32(cpu, kKernInvalidArgument);
                return true;
            }
            const uint32_t span = static_cast<uint32_t>(size + align);
            const uint32_t wide = mappings_.map(0, span);
            if (!wide) {
                ret32(cpu, kKernNoSpace);
                return true;
            }
            const uint32_t aligned = static_cast<uint32_t>((wide + mask) & ~static_cast<uint64_t>(mask));
            if (aligned > wide) mappings_.unmap(wide, aligned - wide);
            const uint64_t end = static_cast<uint64_t>(aligned) + size;
            const uint32_t rounded_end = static_cast<uint32_t>(
                (end + GuestMappings::kPageSize - 1) & ~static_cast<uint64_t>(GuestMappings::kPageSize - 1));
            if (static_cast<uint64_t>(wide) + span > rounded_end)
                mappings_.unmap(rounded_end, wide + span - rounded_end);
            memory.write<uint32_t>(out, aligned);
            ret32(cpu, kKernSuccess);
            return true;
        }
        uint32_t got = mappings_.map(at, size);
        if (!got) {
            ret32(cpu, kKernNoSpace);
            return true;
        }
        memory.write<uint32_t>(out, got);
        ret32(cpu, kKernSuccess);
        return true;
    }
