// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: zlib and gz files, ctype, libstdc++'s file streams made and unmade, and __dynamic_cast.
    // The host stream beside the guest's at `g`. `kind` is 'i' or 'd' for a
    // call that is only one direction's: inflate() of a stream deflateInit
    // made is Z_STREAM_ERROR in zlib, which tells the two states apart, and
    // is the same answer here without handing one function the other's state.
    //
    // Found by the `state` word the init wrote into the guest's z_stream, not
    // by where the z_stream is: see ZStreams.
    ZStreams& z_streams = zStreams();
    auto z_identity = [&](uint32_t g) -> uint32_t {
        return g && range(g, kZSize) ? memory.read<uint32_t>(g + kZState) : 0;
    };
    // A new identity written into the guest's stream: sixteen bytes of the
    // guest's heap, which nothing reads and whose address is the point.
    auto z_name = [&](uint32_t g) -> uint32_t {
        const uint32_t id = heap_.alloc(16);
        if (id) {
            memset(memory.host(id), 0, 16);
            memory.write<uint32_t>(g + kZState, id);
        }
        return id;
    };
    auto z_find = [&](uint32_t g, char kind = 0) -> z_stream* {
        const uint32_t id = z_identity(g);
        if (!id) return nullptr;
        std::lock_guard<std::mutex> lock(z_streams.lock);
        auto it = z_streams.map.find(id);
        if (it == z_streams.map.end()) return nullptr;
        if (kind && (kind == 'd') != it->second.deflating) return nullptr;
        return it->second.zs;
    };
    // In and out on every call, because the guest advances the pointers itself
    // between calls as often as it lets zlib do it.
    auto z_load = [&](uint32_t g, z_stream* zs) -> bool {
        uint32_t in = memory.read<uint32_t>(g + kZNextIn);
        uint32_t avail_in = memory.read<uint32_t>(g + kZAvailIn);
        uint32_t out = memory.read<uint32_t>(g + kZNextOut);
        uint32_t avail_out = memory.read<uint32_t>(g + kZAvailOut);
        // A pointer the guest gave is passed on even where the count beside
        // it is zero. zlib checks the pointers itself -- a null next_out is
        // Z_STREAM_ERROR and a null next_in with a non-zero avail_in is too --
        // and handing it null for "nothing to do here" turns the Z_BUF_ERROR a
        // device would have answered into a stream error. A guest's first
        // inflate of a stream can be that call: no output room yet, a real
        // pointer, and -2 where the phone of the day said -5.
        uint8_t* in_p = avail_in ? range(in, avail_in)
                        : (in && memory.isMapped(in)) ? memory.host(in)
                                                   : nullptr;
        uint8_t* out_p = avail_out ? range(out, avail_out)
                         : (out && memory.isMapped(out)) ? memory.host(out)
                                                      : nullptr;
        if ((avail_in && !in_p) || (avail_out && !out_p)) return false;
        zs->next_in = in_p;
        zs->avail_in = avail_in;
        zs->next_out = out_p;
        zs->avail_out = avail_out;
        // And the two running totals, which zlib only ever adds to: a guest
        // may set them between calls, and one that zeroes total_out before
        // each inflate reads it afterwards as what that call produced. Kept
        // on this side they went on counting from the stream's start, and
        // such a guest copied two, three, four buffers' worth out of one.
        zs->total_in = memory.read<uint32_t>(g + kZTotalIn);
        zs->total_out = memory.read<uint32_t>(g + kZTotalOut);
        return true;
    };
    // `io` is false for the calls that do not touch the four fields the
    // guest fills in itself.
    //
    // inflateInit2_ leaves next_in, avail_in, next_out and avail_out exactly
    // as they were -- zlib's own documentation says the application may set
    // them before or after the init -- and this side used to write its own
    // freshly zeroed stream over all four. cocos2d sets them before, which
    // makes that a silent, total failure: ZipUtils_inflateMemory fills the
    // stream, inits it, and then inflates with avail_in of nothing. Z_BUF_ERROR
    // is not one of the cases its loop gives up on, so it doubles the output
    // buffer instead -- 256 KB, 512 KB, and on to 512 MB -- and comes back with
    // no texture.
    auto z_store = [&](uint32_t g, z_stream* zs, bool io = true) {
        // Written back as guest addresses: what zlib advanced is a host
        // pointer into the window, and the guest only understands the offset.
        const uint8_t* base = memory.base();
        if (io) {
            if (zs->next_in) {
                memory.write<uint32_t>(g + kZNextIn,
                                    static_cast<uint32_t>(zs->next_in - base));
            }
            memory.write<uint32_t>(g + kZAvailIn, zs->avail_in);
            if (zs->next_out) {
                memory.write<uint32_t>(g + kZNextOut,
                                    static_cast<uint32_t>(zs->next_out - base));
            }
            memory.write<uint32_t>(g + kZAvailOut, zs->avail_out);
        }
        memory.write<uint32_t>(g + kZTotalIn,
                            static_cast<uint32_t>(zs->total_in));
        memory.write<uint32_t>(g + kZTotalOut,
                            static_cast<uint32_t>(zs->total_out));
        memory.write<uint32_t>(g + kZDataType,
                            static_cast<uint32_t>(zs->data_type));
        memory.write<uint32_t>(g + kZAdler,
                            static_cast<uint32_t>(zs->adler));
        // The message is a pointer to zlib's own constant, which the guest
        // cannot follow. Zero says "no message", which is what a guest that
        // prints it will report rather than following a host address.
        memory.write<uint32_t>(g + kZMsg, 0);
    };
    if (sym == "_inflateInit_" || sym == "_inflateInit2_" ||
        sym == "_deflateInit_" || sym == "_deflateInit2_") {
        uint32_t g = a.next();
        const bool inflating = sym.str()[1] == 'i';
        // inflateInit_(strm, version, size) against
        // inflateInit2_(strm, windowBits, version, size); deflateInit_ takes a
        // level where inflateInit_ takes nothing, and deflateInit2_ takes five.
        //
        // The window of the two short forms is 15 in both directions, which
        // is the zlib format: a two-byte header, the deflate data, and the
        // adler32 of what went in. deflateInit_ is by definition
        // deflateInit2_(strm, level, Z_DEFLATED, MAX_WBITS, 8,
        // Z_DEFAULT_STRATEGY). It was -15 here, the raw data with neither
        // header nor check, and what a guest compressed that way could be
        // inflated by nothing that expected what a device writes -- the
        // guest's own inflateInit_ first of all: a save written in one place
        // and read back in another failed its header check. The window of
        // the long forms is the guest's word, as it is: negative for raw,
        // 16 more for gzip, and for inflate 32 more to take either wrapper
        // and 0 to take the size the header names. zlib refuses what it does
        // not allow, and that answer is the guest's.
        int level = Z_DEFAULT_COMPRESSION, window = MAX_WBITS;
        int method = Z_DEFLATED, memory_level = 8, strategy = Z_DEFAULT_STRATEGY;
        if (sym == "_inflateInit2_") {
            window = static_cast<int32_t>(a.next());
        } else if (sym == "_deflateInit_") {
            level = static_cast<int32_t>(a.next());
        } else if (sym == "_deflateInit2_") {
            level = static_cast<int32_t>(a.next());
            method = static_cast<int32_t>(a.next());
            window = static_cast<int32_t>(a.next());
            memory_level = static_cast<int32_t>(a.next());
            strategy = static_cast<int32_t>(a.next());
        }
        // The last two of every form: the version of the header the guest was
        // compiled against and the size of its z_stream. zlib checks them
        // before it looks at the stream -- another major version, or a
        // z_stream of another size, is Z_VERSION_ERROR -- and the size it
        // checks against here is the guest's, 56, not the host's.
        const uint32_t version = a.next();
        const int32_t stream_size = static_cast<int32_t>(a.next());
        if (!version || !range(version, 1) || memory.read<uint8_t>(version) != ZLIB_VERSION[0] ||
            stream_size != static_cast<int32_t>(kZSize)) {
            ret32(cpu, static_cast<uint32_t>(Z_VERSION_ERROR));
            return true;
        }
        if (!g || !range(g, kZSize)) { ret32(cpu, Z_STREAM_ERROR); return true; }
        auto* zs = new z_stream{};
        // Never the guest's zalloc: it is guest code, and zlib would call it
        // from here with no interpreter to run it on.
        zs->zalloc = nullptr;
        zs->zfree = nullptr;
        zs->opaque = nullptr;
        int rc = inflating ? inflateInit2_(zs, window, ZLIB_VERSION, (int)sizeof(z_stream))
                           : deflateInit2_(zs, level, method, window, memory_level, strategy,
                                           ZLIB_VERSION, (int)sizeof(z_stream));
        if (rc != Z_OK) {
            delete zs;
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        const uint32_t id = z_name(g);
        if (!id) {
            if (inflating) inflateEnd(zs); else deflateEnd(zs);
            delete zs;
            ret32(cpu, static_cast<uint32_t>(Z_MEM_ERROR));
            return true;
        }
        z_streams.put(id, zs, !inflating);
        // Not the four the guest owns: see z_store.
        z_store(g, zs, false);
        ret32(cpu, Z_OK);
        return true;
    }
    if (sym == "_inflate" || sym == "_deflate") {
        uint32_t g = a.next();
        int flush = static_cast<int32_t>(a.next());
        z_stream* zs = z_find(g, sym == "_inflate" ? 'i' : 'd');
        if (!zs || !z_load(g, zs)) { ret32(cpu, Z_STREAM_ERROR); return true; }
        const uLong in_before = zs->avail_in, out_before = zs->avail_out;
        int rc = sym == "_inflate" ? inflate(zs, flush) : deflate(zs, flush);
        // What it did with what it was given. A guest that inflates into a
        // buffer it doubles until the stream ends -- which is the ordinary way
        // to write this loop -- doubles for ever if the end never comes, and
        // takes the arena from 1 MB to 512 MB that way before
        // asking for a gigabyte. Whether the fault is the data or this side is
        // one line: input consumed and output produced say it is working and
        // the stream is simply long, and zeroes say it is not.
        //
        // The first 24 of each session: the count is put back when a session
        // ends, see ZStreams. Counted for the process, one guest's images
        // used all of it and the next guest's calls were made in silence.
        {
            if (z_streams.said.fetch_add(1, std::memory_order_relaxed) < 24) {
                NSLog(@"ios32: %s(flush %d) -> %d; in %lu -> %lu, out %lu -> "
                      @"%lu, total in %lu out %lu",
                      sym.c_str() + 1, flush, rc, (unsigned long)in_before,
                      (unsigned long)zs->avail_in, (unsigned long)out_before,
                      (unsigned long)zs->avail_out, (unsigned long)zs->total_in,
                      (unsigned long)zs->total_out);
            }
        }
        z_store(g, zs);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // Changing the level or the strategy part-way through a stream. zlib
    // flushes what is already compressed when it has to, so the guest's own
    // buffers move and have to be carried both ways like every other call
    // here. A downloader may set the level once per transfer.
    if (sym == "_deflateParams") {
        uint32_t g = a.next();
        int level = static_cast<int32_t>(a.next());
        int strategy = static_cast<int32_t>(a.next());
        z_stream* zs = z_find(g, 'd');
        if (!zs || !z_load(g, zs)) { ret32(cpu, Z_STREAM_ERROR); return true; }
        int rc = deflateParams(zs, level, strategy);
        z_store(g, zs);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // A preset dictionary, the guest's bytes, for either direction.
    if (sym == "_inflateSetDictionary" || sym == "_deflateSetDictionary") {
        const uint32_t g = a.next(), dict = a.next(), len = a.next();
        z_stream* zs = z_find(g, sym == "_inflateSetDictionary" ? 'i' : 'd');
        if (!zs || (len && !range(dict, len))) { ret32(cpu, Z_STREAM_ERROR); return true; }
        const int rc = sym == "_inflateSetDictionary"
                           ? inflateSetDictionary(zs, len ? memory.host(dict) : nullptr, len)
                           : deflateSetDictionary(zs, len ? memory.host(dict) : nullptr, len);
        z_store(g, zs, false);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // A second stream in the first one's state, under the guest's second
    // z_stream: zlib copies the window, and the four fields the guest owns are
    // copied as the guest's own words.
    if (sym == "_inflateCopy") {
        const uint32_t dst = a.next(), src = a.next();
        z_stream* from = z_find(src, 'i');
        if (!from || !range(dst, kZSize) || !range(src, kZSize)) { ret32(cpu, Z_STREAM_ERROR); return true; }
        auto* copy = new z_stream{};
        const int rc = inflateCopy(copy, from);
        if (rc != Z_OK) {
            delete copy;
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The guest's words copied, and then a state of its own over the
        // source's: the copy is a second stream, as zlib's is.
        memcpy(memory.host(dst), memory.host(src), kZSize);
        const uint32_t id = z_name(dst);
        if (!id) {
            inflateEnd(copy);
            delete copy;
            memory.write<uint32_t>(dst + kZState, 0);
            ret32(cpu, static_cast<uint32_t>(Z_MEM_ERROR));
            return true;
        }
        z_streams.put(id, copy, false);
        ret32(cpu, Z_OK);
        return true;
    }
    if (sym == "_inflateEnd" || sym == "_deflateEnd") {
        uint32_t g = a.next();
        // Ended as the kind it was made, whichever of the two the guest
        // called: each function frees only its own state, and zlib answers
        // the other's with Z_STREAM_ERROR and frees nothing.
        //
        // By the state the guest's stream holds now, wherever the stream has
        // been moved to; and the state is cleared, as zlib clears it, so
        // that a second end of the same z_stream -- or of the copy it was
        // made from -- is Z_STREAM_ERROR and not another stream's end.
        const uint32_t id = z_identity(g);
        ZStreams::Entry e;
        if (id) {
            std::lock_guard<std::mutex> lock(z_streams.lock);
            auto it = z_streams.map.find(id);
            if (it != z_streams.map.end()) { e = it->second; z_streams.map.erase(it); }
        }
        z_stream* zs = e.zs;
        if (!zs) { ret32(cpu, Z_STREAM_ERROR); return true; }
        int rc = e.deflating ? deflateEnd(zs) : inflateEnd(zs);
        delete zs;
        heap_.free(id);
        memory.write<uint32_t>(g + kZState, 0);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // The reset that changes the window as well, and the one that keeps the
    // dictionary: a reset in every other respect, the window's bits riding in
    // with it. A guest resets a stream this way between the files it inflates.
    if (sym == "_inflateReset2" || sym == "_inflateResetKeep") {
        uint32_t g = a.next();
        const int bits = sym == "_inflateReset2" ? static_cast<int32_t>(a.next()) : 0;
        z_stream* zs = z_find(g, 'i');
        if (!zs) { ret32(cpu, Z_STREAM_ERROR); return true; }
        int rc = sym == "_inflateReset2" ? inflateReset2(zs, bits) : inflateResetKeep(zs);
        z_store(g, zs, false);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    if (sym == "_inflateReset" || sym == "_deflateReset" || sym == "_inflateSync") {
        uint32_t g = a.next();
        z_stream* zs = z_find(g, sym == "_deflateReset" ? 'd' : 'i');
        if (!zs) { ret32(cpu, Z_STREAM_ERROR); return true; }
        // A reset leaves the guest's four fields where they are; a sync is a
        // read, and skips input to find the next block boundary. So only one
        // of these three takes the input side in and gives it back.
        const bool syncing = sym == "_inflateSync";
        if (syncing && !z_load(g, zs)) { ret32(cpu, Z_STREAM_ERROR); return true; }
        int rc = sym == "_inflateReset"  ? inflateReset(zs)
                 : sym == "_deflateReset" ? deflateReset(zs)
                                          : inflateSync(zs);
        z_store(g, zs, syncing);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    }  // and on into case 139
    // The one-shot pair, which own no state and so need none of the above.
    case 139: {
    if (sym == "_uncompress" || sym == "_compress" || sym == "_compress2") {
        uint32_t dst = a.next();
        uint32_t dst_len_p = a.next();
        uint32_t src = a.next();
        uint32_t src_len = a.next();
        int level = sym == "_compress2" ? static_cast<int32_t>(a.next())
                                        : Z_DEFAULT_COMPRESSION;
        uLongf cap = dst_len_p ? memory.read<uint32_t>(dst_len_p) : 0;
        uint8_t* dst_p = range(dst, cap);
        uint8_t* src_p = range(src, src_len);
        if (!dst_len_p || !dst_p || !src_p) { ret32(cpu, Z_BUF_ERROR); return true; }
        int rc = sym == "_uncompress"
                     ? uncompress(dst_p, &cap, src_p, src_len)
                     : compress2(dst_p, &cap, src_p, src_len, level);
        memory.write<uint32_t>(dst_len_p, static_cast<uint32_t>(cap));
        // A failure here is invisible from outside: the guest is handed back
        // the buffer it passed in, untouched, and uploads it as a texture. A
        // 512x512 image that comes out one flat colour is what that looks like
        // on screen, with nothing in the log to say why.
        if (rc != Z_OK) {
            static uint64_t failed = 0;
            if (++failed <= 10) {
                NSLog(@"ios32: %s(%u bytes -> room for %u) failed with %d",
                      sym.c_str() + 1, src_len,
                      memory.read<uint32_t>(dst_len_p), rc);
            }
        }
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    }  // and on into case 140
    // zlib's CRC table, which a guest indexes itself rather than calling
    // crc32() for. The answer is a host address the guest cannot follow, so
    // the table is copied into the guest's own memory once and that address is
    // what comes back -- the same bargain CFDataGetBytePtr makes, and safe for
    // the same reason: the table is constant.
    case 140: {
    if (sym == "_get_crc_table") {
        // One per bridge, in the cells strerror's answers are kept in: the
        // address is in this session's heap and means nothing in the next.
        uint32_t& table_addr = string_cells_["\1crc_table"];
        if (!table_addr) {
            const z_crc_t* src = get_crc_table();
            constexpr uint32_t kEntries = 256;
            table_addr = heap_.alloc(kEntries * 4);
            if (table_addr) {
                for (uint32_t i = 0; i < kEntries; ++i) {
                    memory.write<uint32_t>(table_addr + i * 4,
                                        static_cast<uint32_t>(src[i]));
                }
            }
        }
        ret32(cpu, table_addr);
        return true;
    }
    }  // and on into case 141
    case 141: {
    if (sym == "_zlibVersion") {
        // A constant the guest only ever compares or prints, so it goes in the
        // guest's own memory rather than being answered with a host address.
        // Per bridge, like the table above.
        uint32_t& version_addr = string_cells_["\1zlibVersion"];
        if (!version_addr) {
            const char* v = ZLIB_VERSION;
            version_addr = heap_.alloc(static_cast<uint32_t>(strlen(v) + 1));
            if (version_addr) {
                memcpy(memory.host(version_addr), v, strlen(v) + 1);
            }
        }
        ret32(cpu, version_addr);
        return true;
    }
    }  // and on into case 142
    // ---- zlib's stdio-shaped layer
    //
    // gzopen writes a real .gz file, through the host's own zlib, in the
    // guest's own container -- there is no reason to do anything else: the
    // path is a real path and the bytes are the guest's. What cannot cross is
    // the gzFile itself, which is a host pointer, so it becomes a handle out
    // of a table of its own exactly as a FILE* does; see kGzFileBase and the
    // note there for why that table lives in this file rather than beside
    // files_.
    //
    // A guest may import the writing half and only that half -- gzopen,
    // gzwrite, gzerror, gzclose, and no gzread at all -- so whatever it makes
    // is a .gz it produces rather than one it reads, and answering the open
    // with nothing would leave it writing into a stream it never got.
    case 142: {
    if (sym == "_gzopen" || sym == "_gzdopen" || sym == "_gzclose" ||
        sym == "_gzwrite" || sym == "_gzread" || sym == "_gzflush" ||
        sym == "_gzerror" || sym == "_gzeof" || sym == "_gzrewind" ||
        sym == "_gzseek" || sym == "_gztell" || sym == "_gzsetparams" ||
        sym == "_gzbuffer" || sym == "_gzgetc" || sym == "_gzputc" || sym == "_gzgets" ||
        sym == "_gzputs") {
        auto gzFor = [&](uint32_t h) -> gzFile {
            uint32_t i = h - kGzFileBase;
            return i < gzFiles().size() ? gzFiles()[i] : nullptr;
        };
        if (sym == "_gzopen" || sym == "_gzdopen") {
            gzFile z = nullptr;
            if (sym == "_gzopen") {
                std::string path = gstr(a.next());
                std::string mode = gstr(a.next());
                // The system volume as fopen sees it; see guestSystemPath.
                if (std::string sys; guestSystemPath(path, &sys)) path = sys;
                z = ::gzopen(path.c_str(), mode.c_str());
            } else {
                int fd = static_cast<int>(a.next());
                std::string mode = gstr(a.next());
                z = ::gzdopen(fd, mode.c_str());
            }
            if (!z) { ret32(cpu, 0); return true; }
            gzFiles().push_back(z);
            ret32(cpu, kGzFileBase + static_cast<uint32_t>(gzFiles().size()) - 1);
            return true;
        }
        const uint32_t handle = a.next();
        gzFile z = gzFor(handle);
        if (!z) {
            // Z_STREAM_ERROR for the ones that answer a zlib code, -1 for the
            // ones that answer a count, and nothing at all for gzerror -- a
            // handle this side never issued is not a stream with an error on
            // it, it is not a stream.
            ret32(cpu, sym == "_gzerror" ? 0 : UINT32_MAX);
            return true;
        }
        // A byte at a time, which a level reader asks for: the byte as an int,
        // or -1 at the end.
        if (sym == "_gzgetc") {
            ret32(cpu, static_cast<uint32_t>((::gzgetc)(z)));  // the function, not the macro
            return true;
        }
        if (sym == "_gzputc") {
            ret32(cpu, static_cast<uint32_t>(::gzputc(z, static_cast<int>(a.next() & 0xFF))));
            return true;
        }
        // A line at a time: gzgets reads into the guest's buffer, to a
        // newline or len - 1 bytes, and answers the buffer or null at the
        // end; gzputs writes a C string and answers how many bytes.
        if (sym == "_gzgets") {
            const uint32_t buf = a.next();
            const int32_t len = static_cast<int32_t>(a.next());
            if (len <= 0 || !range(buf, static_cast<uint32_t>(len))) return bail(sym.c_str());
            char* got = ::gzgets(z, reinterpret_cast<char*>(memory.host(buf)), len);
            ret32(cpu, got ? buf : 0);
            return true;
        }
        if (sym == "_gzputs") {
            const std::string text = gstr(a.next());
            ret32(cpu, static_cast<uint32_t>(::gzputs(z, text.c_str())));
            return true;
        }
        if (sym == "_gzwrite" || sym == "_gzread") {
            uint32_t buf = a.next(), len = a.next();
            if (len && !range(buf, len)) return bail(sym.c_str());
            void* bytes = len ? static_cast<void*>(memory.host(buf)) : nullptr;
            const int got = sym == "_gzwrite" ? ::gzwrite(z, bytes, len)
                                              : ::gzread(z, bytes, len);
            ret32(cpu, static_cast<uint32_t>(got));
            return true;
        }
        if (sym == "_gzclose") {
            // The slot is emptied before the close, so that the end-of-session
            // sweep cannot close the same stream a second time.
            gzFiles()[handle - kGzFileBase] = nullptr;
            ret32(cpu, static_cast<uint32_t>(::gzclose(z)));
            return true;
        }
        if (sym == "_gzerror") {
            uint32_t out = a.next();
            int code = 0;
            const char* text = ::gzerror(z, &code);
            if (out && range(out, 4)) memory.write<int32_t>(out, code);
            // The message is zlib's own static string, which the guest cannot
            // read: it goes into a cell keyed by the text, the same way
            // strerror's does, so a caller that keeps the pointer keeps
            // something that stays valid.
            std::string answer = text ? text : "";
            auto& cell = string_cells_[answer];
            if (!cell) {
                cell = heap_.alloc(static_cast<uint32_t>(answer.size()) + 1);
                if (cell) {
                    memory.writeBytes(cell, answer.data(), answer.size());
                    memory.write<uint8_t>(cell + static_cast<uint32_t>(answer.size()), 0);
                }
            }
            ret32(cpu, cell);
            return true;
        }
        if (sym == "_gzflush") {
            ret32(cpu, static_cast<uint32_t>(::gzflush(z, static_cast<int32_t>(a.next()))));
            return true;
        }
        if (sym == "_gzeof") { ret32(cpu, static_cast<uint32_t>(::gzeof(z))); return true; }
        if (sym == "_gzrewind") {
            ret32(cpu, static_cast<uint32_t>(::gzrewind(z)));
            return true;
        }
        if (sym == "_gzseek") {
            // z_off_t is a long, which is one word in the guest and eight
            // here: the offset arrives as a single word and is sign-extended
            // rather than read as a pair.
            const int32_t off = static_cast<int32_t>(a.next());
            const int whence = static_cast<int32_t>(a.next());
            ret32(cpu, static_cast<uint32_t>(::gzseek(z, off, whence)));
            return true;
        }
        if (sym == "_gztell") {
            ret32(cpu, static_cast<uint32_t>(::gztell(z)));
            return true;
        }
        if (sym == "_gzbuffer") {
            ret32(cpu, static_cast<uint32_t>(::gzbuffer(z, a.next())));
            return true;
        }
        const int level = static_cast<int32_t>(a.next());
        ret32(cpu, static_cast<uint32_t>(
                       ::gzsetparams(z, level, static_cast<int32_t>(a.next()))));
        return true;
    }
    }  // and on into case 143
    // <ctype.h> as the guest's compiler expanded it. tolower() and its family
    // are macros there, and what they call is the double-underscore function
    // underneath -- so an app that includes the header and one that calls the
    // library function by name import different symbols.
    // The four-underscore spellings are the same two functions: the header
    // declares `__tolower_l`, and the linker's leading underscore makes that
    // `____tolower_l` in an import table, and an app may import either.
    case 143: {
    if (sym == "___tolower" || sym == "___toupper" || sym == "___tolower_l" ||
        sym == "___toupper_l" || sym == "____tolower_l" ||
        sym == "____toupper_l") {
        const int c = static_cast<int32_t>(a.next());
        const bool up = sym == "___toupper" || sym == "___toupper_l" ||
                        sym == "____toupper_l";
        ret32(cpu, static_cast<uint32_t>(up ? toupper(c) : tolower(c)));
        return true;
    }
    }  // and on into case 144
    // The classification half. __maskrune answers with the flags the rune
    // table holds for a character, and every is*() macro is a test against it,
    // so bridging the one function answers all of them.
    case 144: {
    if (sym == "___maskrune" || sym == "___istype" || sym == "___isctype" ||
        sym == "___maskrune_l" || sym == "___istype_l") {
        const int c = static_cast<int32_t>(a.next());
        const uint32_t mask = a.next();
        const uint32_t flags =
            (c >= -1 && c < 256) ? static_cast<uint32_t>(__maskrune(c, mask)) : 0;
        // __maskrune answers the flags themselves; __istype answers whether
        // any of the asked-for ones are set.
        const bool boolean = sym != "___maskrune" && sym != "___maskrune_l";
        ret32(cpu, boolean ? (flags != 0 ? 1u : 0u) : flags);
        return true;
    }
    }  // and on into case 145
    case 145: {
    // The host's own ticks, in the host's own timebase -- which on Apple
    // silicon is the 24 MHz clock, 125/3, that a device answers too. They used
    // to be nanoseconds over a timebase of 1/1, which is a consistent pair on
    // its own but not with the guest's other clocks: CVGetCurrentHostTime and
    // every AudioTimeStamp's mHostTime are host ticks, and a guest converting
    // one of those with this timebase was off by 125/3. A difference of ticks
    // kept in 32 bits also lasts three minutes now rather than four seconds.
    //
    // mach_approximate_time is the same count read more cheaply on a device,
    // and iOS 8 added it: an app that looks for it by name finds it, as on an
    // iPhone 5.
    if (sym == "_mach_absolute_time" || sym == "_mach_approximate_time") {
        ret64(cpu, mach_absolute_time());
        return true;
    }
    }  // and on into case 146
    // The ratio the guest multiplies mach_absolute_time by to get nanoseconds:
    // the host's, since the ticks above are the host's.
    case 146: {
    if (sym == "_mach_timebase_info") {
        uint32_t info = a.next();
        if (info) {
            mach_timebase_info_data_t tb{};
            mach_timebase_info(&tb);
            memory.write<uint32_t>(info, tb.numer ? tb.numer : 1);
            memory.write<uint32_t>(info + 4, tb.denom ? tb.denom : 1);
        }
        ret32(cpu, 0);  // KERN_SUCCESS
        return true;
    }
    }  // and on into case 147

    // ---- std::ifstream and std::ofstream
    //
    // basic_filebuf is refused -- see the iostreams block below for why its
    // size is a Darwin ABI number rather than anything readable -- so a file
    // stream is shadowed by a host FILE* instead. What makes that work is that
    // the file stream's own layout never has to be right: the guest reaches
    // the state word through the vptr, and the object gets a stub vtable whose
    // virtual-base offset is zero, so `this`, its basic_ios and its streambuf
    // are all the same address.
    //
    // A guest's texture loader is where that read is visible:
    //
    //     ldr r0, [sp, #0x98]   ; the vptr
    //     add r1, sp, #0x98     ; the ifstream
    //     ldr r0, [r0, #-12]    ; the virtual-base offset
    //     add r0, r1            ; -> basic_ios
    //     ldr r1, [r0, #0x14]   ; _M_streambuf_state
    //
    // -- which is also where the +20 the whole iostreams block uses for the
    // stream state was read out of, and where the vptr[-3] convention was.
    // It then calls seekg, tellg, seekg and read on that same sp+0x98, so the
    // istream subobject of an ifstream really is at offset zero.
    //
    // The record goes in cxx_bufs_ alongside the string streams, which is what
    // lets one set of istream and ostream shims serve both; streams_ keeps the
    // same FILE* so that closeOpenFiles still finds a file a session left open.
    case 147: {
    auto streamFor = [&](uint32_t self) -> FILE** {
        for (auto& [addr, fp] : streams_) {
            if (self >= addr && self - addr < 256) return &fp;
        }
        return nullptr;
    };
    // openmode -> what fopen calls the same thing. in|out is a stream that
    // must not truncate, which is "r+" rather than "w+".
    auto fileMode = [](uint32_t mode) -> const char* {
        const bool in = (mode & kModeIn) != 0, out = (mode & kModeOut) != 0;
        const bool trunc = (mode & kModeTrunc) != 0, app = (mode & kModeApp) != 0;
        const bool binary = (mode & kModeBinary) != 0;
        if (app) return binary ? "ab" : "a";
        if (in && out) return trunc ? (binary ? "w+b" : "w+") : (binary ? "r+b" : "r+");
        if (out) return binary ? "wb" : "w";
        return binary ? "rb" : "r";
    };
    // `asked` separates the two callers: a default constructor registers a
    // stream that has not been given a name yet, and everything else is a
    // request to open the name it carries. The distinction is the whole of the
    // state word below -- and an empty name is a request like any other, which
    // libstdc++ answers by handing "" to fopen and failing.
    //
    // And `complete` is the complete-object constructor, C1, alone: the one
    // call that makes the stream's basic_ios, and so the one that owes it a
    // locale. The base-object constructor is handed a virtual base its caller
    // built -- through basic_ios::init, which seats one -- and open() a
    // stream that exists.
    auto openFileStream = [&](uint32_t self, const std::string& path,
                              uint32_t mode, bool asked, bool complete) {
        // The stand-in vtable. Zero in front of the address point so that the
        // virtual-base offset a guest reads there is zero -- `this`, its
        // basic_ios and its streambuf are then all the same address, which is
        // what makes shadowing the object by a host FILE* work at all.
        //
        // And the two slots behind it are the destructors, which they were not:
        // the whole table was zeroed and a guest that *dispatched* through it
        // branched to address zero. basic_istream declares exactly one virtual
        // -- its destructor -- and basic_ifstream adds none, so those two slots
        // are the whole of the table and it is now complete rather than merely
        // safe to read. `delete` goes through the second.
        //
        // CryptoPP's FileStore is what asked. It holds its std::ifstream by
        // pointer, news it and deletes it, so a file read through it ended in
        // `no IR at pc at 0`, five calls below anything that logs.
        const bool reading = (mode & kModeIn) != 0;
        const bool gcc = fileStreamLayout(objc) == 1;
        const uint32_t ios_at = gcc ? kFileStreamIosGcc : kFileStreamIos;
        uint32_t& table = stream_vtable_[(reading ? 0 : 1) + (gcc ? 4 : 0)];
        if (!table) {
            const uint32_t block = heap_.alloc(32);
            if (block) {
                memset(memory.host(block), 0, 32);
                const uint32_t at = block + 12;
                // vptr[-3]: where basic_ios is. See kFileStreamIos.
                memory.write<uint32_t>(block, ios_at);
                const Loader& img = interpreter.loaderRef();
                memory.write<uint32_t>(at, img.trapForSymbol(
                    reading ? "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev"
                            : "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED1Ev"));
                memory.write<uint32_t>(at + 4, img.trapForSymbol(
                    reading ? "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED0Ev"
                            : "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED0Ev"));
                table = at;
            }
        }
        memory.write<uint32_t>(self, table);
        // The filebuf, as a filebuf: its vptr at +8 and the rest zero, so
        // that a guest reaching it the way inline rdbuf() does -- this + 8,
        // not through basic_ios -- finds a streambuf whose buffer pointers
        // are empty and whose virtuals are this side's, which find the record
        // below by the address 8 bytes in. A guest may call
        // rdbuf()->pubsetbuf() on its log the moment it opens it; with
        // basic_ios at `this`, the word it called through was the stream's
        // width.
        if (memory.regionEnd(self) >= static_cast<uint64_t>(self) + ios_at + kIosSize) {
            memset(memory.host(self + kFileStreamBuf), 0, ios_at - kFileStreamBuf);
            const uint32_t fvt = iostreamTable("__ZTVSt13basic_filebufIcSt11char_traitsIcEE",
                                               interpreter.loaderRef(), objc);
            if (fvt) memory.write<uint32_t>(self + kFileStreamBuf, fvt + 8);
        }
        FILE* fp = path.empty() ? nullptr : ::fopen(path.c_str(), fileMode(mode));
        // ios::ate is "open, then seek to the end", which is how a guest asks a
        // file how big it is: it opens with in|ate|binary and sizes its buffer
        // by tellg(). Left at the start, the size is zero and nothing is read.
        if (fp && (mode & kModeAte)) ::fseek(fp, 0, SEEK_END);
        // Reported on the same budget as fopen. A stream that fails to open
        // sets failbit and returns, and the caller may not look for a long
        // while -- CRI's movie player turns it into a player status three
        // layers up, by which point nothing names the file. The empty name is
        // reported too, and is the line that was missing: a guest asks the
        // bundle for a config file that is not in it, gets back nothing, and
        // opens that -- see the state word below.
        if (asked && fopen_reports_ < 40) {
            ++fopen_reports_;
            NSLog(@"ios32: fstream::open(\"%s\", %s) -> %s", path.c_str(),
                  fileMode(mode), fp ? "ok" : "FAILED");
        }
        watchStream(path, fileMode(mode), fp != nullptr);
        streams_[self] = fp;
        CxxStreamBuf& st = cxx_bufs_[self];
        st = CxxStreamBuf{};
        st.mode = mode;
        st.file = fp;
        // A file stream whether or not it has a file yet: an inlined
        // ifstream::open opens the filebuf eight bytes in, and filebuf::open
        // finds the stream's state by this mark (see streamFileOf). Unmarked,
        // a stream made with no name had its file opened into a second state
        // the reads never consult -- Ogre's FileSystemArchive does exactly
        // that.
        st.is_file = true;
        const uint32_t ios = self + ios_at;
        cxx_ios_buf_[ios] = self;
        // _M_streambuf, for a guest that asks basic_ios for its buffer: the
        // filebuf above.
        memory.write<uint32_t>(ios + kIosStreambuf, self + kFileStreamBuf);
        // __basic_file's FILE*, read by an inline is_open(). Any word but
        // zero says open; the guest never dereferences it.
        memory.write<uint32_t>(self + kFileStreamBuf + kFileBufBasicFile, fp ? 1u : 0u);
        // libstdc++ sets failbit when the open does not succeed, and the guest
        // reads that state directly. Nothing to open yet is not a failure; a
        // name that cannot be opened is, whether or not the name is empty.
        // A guest's SDK can ask whether a file exists by constructing an
        // ifstream on it and reading this word back, so answering "good" for
        // the empty name told it a file it had never found was there, and the
        // parse of that file failed where the missing file would have been
        // forgiven.
        memory.write<uint32_t>(ios + kIosState, (fp || !asked) ? 0u : kFailBit);
        // And the rest of the basic_ios the insertion path reads, which a file
        // stream never had: the object is the guest's own, nothing memsets it
        // the way makeStream memsets a string stream's, and every field below
        // was whatever the guest's stack or heap left there. An insertion pads
        // to `width` with `fill`, so a leftover word was a pad of that many
        // characters: a logger wrote megabytes of spaces in front of each line.
        // The values are basic_ios::init's own.
        memory.write<uint32_t>(ios + kIosWidth, 0);
        memory.write<uint32_t>(ios + kIosFlags, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(ios + kIosPrecision, 6);
        memory.write<uint8_t>(ios + kIosFillInit, 0);  // so fill() answers ' '
        // _M_exception and _M_tie, which init() zeroes too and which were the
        // same leftovers: a stale word in _M_tie is a stream the next sentry
        // flushes and sets badbit in. See the fstream constructor.
        memory.write<uint32_t>(ios + 16, 0);   // _M_exception
        memory.write<uint32_t>(ios + 112, 0);  // _M_tie
        // And _M_ios_locale, which init() sets and which was the same
        // leftover: a word of the frame before, taken for a counted _Impl by
        // whoever copied the stream's locale. Only as far into basic_ios as
        // the smallest stream of this kind reaches from where the session
        // puts it -- see kIfstreamLeast and seatIosLocale.
        if (complete) {
            const uint32_t least = reading ? kIfstreamLeast : kOfstreamLeast;
            seatIosLocale(interpreter, objc, err, ios, least - ios_at);
        }
    };
    auto closeFileStream = [&](uint32_t self, bool erase) {
        auto it = cxx_bufs_.find(self);
        if (it != cxx_bufs_.end()) {
            if (it->second.file && stream_watch_left_ > 0)
                NSLog(@"ios32: stream watch: closing the stream at %#x %ld bytes in", self,
                      ::ftell(it->second.file));
            if (it->second.file) ::fclose(it->second.file);
            it->second.file = nullptr;
            if (erase) cxx_bufs_.erase(it);
        }
        // Emptied as well as erased, and in that order: the erase is by the
        // address the destructor arrived on and streamFor accepts a subobject
        // 256 bytes above it, so the two need not name the same entry -- and
        // one left holding a closed FILE* is one closeOpenFiles closes again.
        if (FILE** fp = streamFor(self)) *fp = nullptr;
        if (memory.regionEnd(self) >= static_cast<uint64_t>(self) + kFileStreamIosGcc + kIosSize)
            memory.write<uint32_t>(self + kFileStreamBuf + kFileBufBasicFile, 0);
        if (erase) {
            streams_.erase(self);
            cxx_ios_buf_.erase(self);
            cxx_ios_buf_.erase(self + kFileStreamIos);
            cxx_ios_buf_.erase(self + kFileStreamIosGcc);
        }
    };
    if (sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1Ev" ||
        sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC2Ev" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1Ev" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC2Ev") {
        const bool reading = sym.find("14basic_ifstream") != std::string_view::npos;
        openFileStream(a.next(), std::string(), reading ? kModeIn : kModeOut,
                       false, sym.find("EEC1E") != std::string_view::npos);
        return true;
    }
    // The constructor that opens. Five apps use this form and none of them
    // calls open() afterwards, so without it the stream is never registered at
    // all and every read off it is answered from a stream that does not exist.
    if (sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode" ||
        sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEEC2EPKcSt13_Ios_Openmode" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC1EPKcSt13_Ios_Openmode" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEEC2EPKcSt13_Ios_Openmode") {
        const bool reading = sym.find("14basic_ifstream") != std::string_view::npos;
        const uint32_t self = a.next();
        const std::string path = gstr(a.next());
        openFileStream(self, path, a.next() | (reading ? kModeIn : kModeOut),
                       true, sym.find("EEC1E") != std::string_view::npos);
        return true;
    }
    if (sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEE4openEPKcSt13_Ios_Openmode") {
        const bool reading = sym.find("14basic_ifstream") != std::string_view::npos;
        const uint32_t self = a.next();
        const std::string path = gstr(a.next());
        closeFileStream(self, false);
        openFileStream(self, path, a.next() | (reading ? kModeIn : kModeOut),
                       true, false);
        return true;
    }
    if (sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEE5closeEv" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEE5closeEv") {
        closeFileStream(a.next(), false);
        return true;
    }
    if (sym == "__ZNKSt14basic_ifstreamIcSt11char_traitsIcEE7is_openEv" ||
        sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEE7is_openEv" ||
        sym == "__ZNKSt14basic_ofstreamIcSt11char_traitsIcEE7is_openEv" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEE7is_openEv") {
        const uint32_t self = a.next();
        auto it = cxx_bufs_.find(self);
        ret32(cpu, it != cxx_bufs_.end() && it->second.file);
        return true;
    }
    // rdbuf() out of line: the stream's own filebuf, which is a member and so
    // an address inside the object rather than a word read out of it -- eight
    // bytes in, behind the vptr and gcount, under either compiler's layout.
    // It is the address openFileStream stores a filebuf's vptr at and hands
    // basic_ios as its buffer, so the two rdbuf()s agree.
    if (sym == "__ZNKSt14basic_ifstreamIcSt11char_traitsIcEE5rdbufEv") {
        ret32(cpu, a.next() + kFileStreamBuf);
        return true;
    }
    // D0 is the deleting destructor, and the storage it should free afterwards
    // is not freed: `delete` pairs with the *guest's* operator delete, and
    // that can be the guest's own -- a local function over its own allocator,
    // not the __ZdlPv this side answers. Freeing from this heap would hand back
    // a block this heap never gave out. So a guest that deletes a file stream
    // leaks the object; closing it, which is the part that matters, still
    // happens.
    if (sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED1Ev" ||
        sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED2Ev" ||
        sym == "__ZNSt14basic_ifstreamIcSt11char_traitsIcEED0Ev" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED1Ev" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED2Ev" ||
        sym == "__ZNSt14basic_ofstreamIcSt11char_traitsIcEED0Ev") {
        closeFileStream(a.next(), true);
        return true;
    }
    }  // and on into case 148

    // ---- C++ runtime
    //
    // operator new has to come out of the guest heap like malloc; the guest
    // stores the pointer in its own objects.
    //
    // The nothrow forms are the same allocation with a second argument that
    // carries nothing: std::nothrow_t is an empty struct and the only thing
    // its reference does is pick this overload. They differ from the throwing
    // ones in what a failure means, and the difference does not reach here --
    // the throwing form has nowhere to throw to either, so both answer null
    // and the guest's own check is what runs.
    case 148: {
    if (sym == "__Znwm" || sym == "__Znam" || sym == "__ZnwmRKSt9nothrow_t" ||
        sym == "__ZnamRKSt9nothrow_t") {
        uint32_t want = a.next();
        asking();
        uint32_t p = heap_.alloc(want, interpreter.freedJustNow());
        ret32(cpu, p);
        return true;
    }
    // __gnu_cxx::free_list::_M_get(size_t), which is where bitmap_allocator
    // gets a block of bitmaps and objects from: operator new of the size and
    // one word more, the size written into that word and the address after it
    // answered. The word is not bookkeeping of this side's. The other half of
    // the list is inline in the guest -- _M_insert reads the size back from
    // one word below what it is handed, to keep its vector of spare blocks in
    // order, and gives a block it has no room for to operator delete at that
    // lower address -- so the block has to begin exactly one word below the
    // answer and say how big it is.
    //
    // The library looks through that vector of spare blocks before it asks
    // for new memory. The vector is a static of the guest's own image and is
    // not looked through here, so a block the guest put back is not handed
    // out again: at most the sixty-four it keeps, and correct without them.
    // `this` is an object with no members and carries nothing.
    if (sym == "__ZN9__gnu_cxx9free_list6_M_getEm") {
        a.next();
        const uint32_t want = a.next();
        if (want > 0xFFFFFFFFu - 4) return bail("__gnu_cxx::free_list::_M_get");
        asking();
        const uint32_t block = heap_.alloc(want + 4);
        if (!block) {
            // The library throws std::bad_alloc here and its caller does not
            // test for null, so a null answered would be written through.
            if (err) *err = "__gnu_cxx::free_list::_M_get: out of guest heap";
            return false;
        }
        memory.write<uint32_t>(block, want);
        ret32(cpu, block + 4);
        return true;
    }
    }  // and on into case 149
    // std::allocator<char>, which is an empty class: constructing one writes
    // nothing and destroying one frees nothing. It exists in the signatures
    // above because every std::string carries one, and the guest passes it by
    // reference and takes a whole argument word for it.
    //
    // Answered rather than left out because a constructor that is not there is
    // not a no-op: the guest's stack slot for the allocator is where it then
    // takes the reference from, and the call it makes to build it is a branch
    // into an import trap with no bridge behind it.
    case 149: {
    if (sym == "__ZNSaIcEC1Ev" || sym == "__ZNSaIcEC2Ev" ||
        sym == "__ZNSaIcEC1ERKS_" || sym == "__ZNSaIcEC2ERKS_" ||
        sym == "__ZNSaIcED1Ev" || sym == "__ZNSaIcED2Ev" ||
        sym == "__ZNSaIwEC1Ev" || sym == "__ZNSaIwEC2Ev" ||
        sym == "__ZNSaIwEC1ERKS_" || sym == "__ZNSaIwEC2ERKS_" ||
        sym == "__ZNSaIwED1Ev" || sym == "__ZNSaIwED2Ev") {
        ret32(cpu, a.next());
        return true;
    }
    }  // and on into case 150
    // The two handlers a program may install and the library then calls at a
    // moment this side never reaches: operator new above answers null instead
    // of running the new-handler, and an exception that nothing catches stops
    // the run here with the type in the message rather than going to terminate.
    //
    // So what these do is remember and hand back the previous one, which is
    // the whole of their contract; the guest's own handler simply never runs.
    // That is a difference the guest can see, and it is the loud direction:
    // where the handler would have printed something and called abort, the run
    // stops with a message naming what could not be answered.
    case 150: {
    if (sym == "__ZSt15set_new_handlerPFvvE" || sym == "__ZSt13set_terminatePFvvE" ||
        sym == "__ZSt13get_terminatev") {
        uint32_t& slot = sym == "__ZSt15set_new_handlerPFvvE" ? new_handler_
                                                              : terminate_handler_;
        const uint32_t was = slot;
        if (sym != "__ZSt13get_terminatev") slot = a.next();
        ret32(cpu, was);
        return true;
    }
    // Whether an exception is being propagated right now. Answered "no", and
    // that is a decision rather than a stub: the guest that asks links
    // libstdc++ statically and its throws never reach this side at all --
    // IOS32_UNWINDWATCH shows not one line for it -- so there is no in-flight
    // exception here to report, and inventing one would be a guess in the
    // direction that does harm.
    //
    // Where it is asked from is basic_ostream::sentry::~sentry, which flushes
    // an unitbuf stream unless an exception is unwinding through it. So the
    // cost of answering "no" while the guest really is unwinding is a flush
    // that need not have happened. Without an answer at all a guest dies on the
    // first line it logs.
    if (sym == "__ZSt18uncaught_exceptionv" || sym == "__ZSt19uncaught_exceptionsv") {
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 151
    case 151: {
    if (sym == "__ZdlPv" || sym == "__ZdaPv" || sym == "__ZdlPvRKSt9nothrow_t" ||
        sym == "__ZdaPvRKSt9nothrow_t") {
        uint32_t p = a.next();
        asking();
        heap_.free(p, interpreter.freedJustNow());
        return true;
    }
    }  // and on into case 152
    // A function-local static's guard is the ObjC bridge's, beside
    // dispatch_once: one caller runs the initialiser and the rest wait for
    // it, which needs to know who is asking. This answered "run it" to every
    // caller until the guard was set, which was safe only while the guest's
    // threads took turns on one context.
    case 152: {
    }  // and on into case 153
    case 153: {
    }  // and on into case 154
    case 154: {
    if (sym == "___cxa_pure_virtual") {
        if (err) *err = "guest called a pure virtual function";
        return false;
    }
    }  // and on into case 155
    // Turning `_ZN3foo3barEv` back into `foo::bar()`, which is the one C++ ABI
    // entry point that is pure arithmetic on a string. Forwarded to the host's
    // own demangler rather than reimplemented: the mangling is the Itanium one
    // on both sides of this, and it is the same library that produced these
    // names in 2016 that is being asked to read them back.
    //
    // What a guest does with the answer is print it. The four-argument protocol
    // is the part that has to be right whatever the string comes out as: a
    // caller that passes a buffer and a length is told the length it should
    // have used, and a caller that passes neither gets an allocation out of the
    // guest's own heap, which is where its free() will look for it.
    case 155: {
    if (sym == "___cxa_demangle") {
        const uint32_t name = a.next();
        const uint32_t out = a.next();
        const uint32_t len_at = a.next();
        const uint32_t status_at = a.next();
        auto setStatus = [&](int32_t s) {
            if (status_at && memory.regionEnd(status_at) >=
                                 static_cast<uint64_t>(status_at) + 4)
                memory.write<uint32_t>(status_at, static_cast<uint32_t>(s));
        };
        // -3 is the ABI's "you passed me nonsense", which is what a null name
        // is -- and what a buffer whose length this cannot read is too, since
        // the buffer may only be resized and a size that cannot be read is a
        // buffer that cannot be written either.
        const bool have_len =
            len_at && memory.regionEnd(len_at) >= static_cast<uint64_t>(len_at) + 4;
        if (!name || (out && !have_len)) {
            setStatus(-3);
            ret32(cpu, 0);
            return true;
        }
        const std::string mangled = guestText(memory, name);
        int host_status = 0;
        char* got = abi::__cxa_demangle(mangled.c_str(), nullptr, nullptr,
                                        &host_status);
        if (!got) {
            // -2 for a name that is not a mangled name, which is what the host
            // answers too; anything else it says is out of memory here.
            setStatus(host_status == -2 ? -2 : -1);
            ret32(cpu, 0);
            return true;
        }
        const size_t need = strlen(got) + 1;
        uint32_t dest = out;
        const uint32_t have = out ? memory.read<uint32_t>(len_at) : 0;
        if (!dest || have < need) {
            // The ABI says the buffer is realloc'd when it is too small, and
            // that the caller's may only have come from malloc. Both are the
            // guest's heap, so this is that realloc: the old block goes back
            // and the guest is told the new address through the return value,
            // which is the only one it is allowed to keep.
            const uint32_t fresh = heap_.alloc(static_cast<uint32_t>(need));
            if (!fresh) {
                ::free(got);
                setStatus(-1);
                ret32(cpu, 0);
                return true;
            }
            if (dest) heap_.free(dest);
            dest = fresh;
        }
        if (uint8_t* p = range(dest, need)) memcpy(p, got, need);
        ::free(got);
        if (overflow) return bail("__cxa_demangle");
        if (have_len) memory.write<uint32_t>(len_at, static_cast<uint32_t>(need));
        setStatus(0);
        ret32(cpu, dest);
        return true;
    }
    }  // and on into case 156
    // dynamic_cast, which is a call and not an instruction: the compiler emits
    // the test itself as a call into libstdc++ with the two type_infos and a
    // hint, and libstdc++ is not here.
    //
    // A game can be built on it. A guest that casts every object it processes,
    // and casts again for every one it draws, stops making GL calls at the
    // first frame of the scene that does with no bridge here, and the screen
    // holds the last frame before that.
    //
    // The decision is LibcBridge::dynamicCast's, which says what the rule is:
    // a cast down an object and a cast across one are answered differently,
    // and the first of them was once answered as the second.
    case 156: {
    if (sym == "___dynamic_cast") {
        const uint32_t src = a.next(), src_type = a.next(), dst_type = a.next();
        const int32_t src2dst = static_cast<int32_t>(a.next());
        lookUpRtti(objc);
        if (!rtti_vptr_[0] && !rtti_vptr_[1] && !rtti_vptr_[2]) {
            // Nothing to tell one kind of type_info from another, so every
            // answer would be a guess. A guest that imports __dynamic_cast
            // without importing the vtables its own type_infos point at has
            // not been seen; refusing says so rather than casting at random.
            if (err)
                *err = "guest asked for dynamic_cast but imports none of the "
                       "C++ ABI type_info vtables, so no type_info can be read";
            return false;
        }
        // A null source casts to null, and so does a cast to or from nothing.
        if (!src || !src_type || !dst_type) {
            ret32(cpu, 0);
            return true;
        }
        ret32(cpu, dynamicCast(memory, src, src_type, dst_type, src2dst));
        return true;
    }
    }  // and on into case 157
