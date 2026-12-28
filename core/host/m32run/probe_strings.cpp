// Part of core/host/m32run.cpp: main's probe --strings.
        if (do_strings) {
            hdr("string shims");
            Interpreter probe(img, memory, loader);
            // Clear of every arena, because one case below needs a region whose
            // end is really an end: the malloc heap alone runs from 0x50000000
            // to 0x80000000, so a string anywhere in it is nowhere near one.
            const uint32_t scratch = 0xC0000000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);

            // Set by every call below, because a shim that returns nothing --
            // and several of the C++ ones do -- leaves r0 holding the poison
            // this fills the registers with, which is the same word a refusal
            // answers. Whether the bridge took the call is then the only thing
            // that separates the two.
            bool declined = false;
            auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                probe.cpu().sp() = scratch + 0x7000;
                uint32_t i = 0;
                for (uint32_t v : regs) {
                    // Past the fourth, an argument is on the stack. The
                    // bridge's Args reads them in the order the procedure call
                    // standard puts them, so a five-argument entry point has
                    // to be given its fifth there rather than in r4.
                    if (i < 4) probe.cpu().r[i] = v;
                    else memory.write<uint32_t>(probe.cpu().sp() + (i - 4) * 4, v);
                    ++i;
                }
                probe.cpu().lr() = 0;
                std::string serr;
                declined = false;
                if (!bridge.libc().call(sym, probe, bridge, &serr)) {
                    declined = true;
                    printf("  %-30s declined: %s\n", sym, serr.c_str());
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto put = [&](uint32_t at, const char* s) {
                memcpy(memory.host(at), s, strlen(s) + 1);
                return at;
            };
            auto num = [&](const char* what, uint32_t v) {
                printf("  %-30s %d\n", what, static_cast<int32_t>(v));
            };
            // Pointers as offsets from the region, so the answers do not move
            // when the region does.
            auto off = [&](const char* what, uint32_t v) {
                printf("  %-30s %d\n", what, v ? static_cast<int>(v - scratch) : -1);
            };
            auto text = [&](const char* what, uint32_t at) {
                printf("  %-30s \"%s\"\n", what,
                       reinterpret_cast<const char*>(memory.host(at)));
            };

            const uint32_t s1 = scratch + 0x100, s2 = scratch + 0x200,
                           dst = scratch + 0x300, big = scratch + 0x1000;
            put(s1, "alpha");
            put(s2, "alphb");
            num("strcmp alpha/alphb", call("_strcmp", {s1, s2}));
            num("strcmp alpha/alpha", call("_strcmp", {s1, s1}));
            num("strncmp first 4", call("_strncmp", {s1, s2, 4}));
            num("strcmp null/alpha", call("_strcmp", {0, s1}));
            num("strcmp null/null", call("_strcmp", {0, 0}));
            num("strcasecmp ALPHA/alpha",
                call("_strcasecmp", {put(dst, "ALPHA"), s1}));
            off("strchr p", call("_strchr", {s1, 'p'}));
            off("strchr q", call("_strchr", {s1, 'q'}));
            off("strrchr a", call("_strrchr", {s1, 'a'}));
            off("strstr pha", call("_strstr", {s1, put(dst, "pha")}));
            num("strspn al", call("_strspn", {s1, put(dst, "al")}));
            num("strcspn h", call("_strcspn", {s1, put(dst, "h")}));
            // No room is no write, not even of the terminator, so the buffer
            // may be null: snprintf(NULL, 0, ...) is how a length is asked for.
            num("snprintf null, 0 measures", call("_snprintf", {0, 0, put(dst, "%d"), 12345}));
            const uint32_t kept = put(scratch + 0x400, "kept");
            num("snprintf with no room", call("_snprintf", {kept, 0, put(dst, "%d"), 7}));
            text("...leaves the buffer", kept);
            // __sprintf_chk(buf, flag, size, fmt, ...) is bounded by the size
            // the compiler measured: a guest copied a server's
            // kilobytes into 256 bytes with one and ran through its own frame.
            {
                const uint32_t buf = scratch + 0x440, after = buf + 8;
                put(after, "next");
                num("sprintf_chk counts it all",
                    call("___sprintf_chk", {buf, 0, 8, put(dst, "%s"),
                                            put(scratch + 0x480, "0123456789abc")}));
                text("...writes what fits", buf);
                text("...and nothing after", after);
                num("sprintf_chk unmeasured, all",
                    call("___sprintf_chk", {buf, 0, 0xFFFFFFFFu, put(dst, "%d"), 1234567}));
                text("...and writes it all", buf);
            }
            // vm_map with an alignment mask, as WebKit's PageAllocationAligned
            // asks for each GC block: 16 KB at 16 KB, placed by the arena.
            {
                const uint32_t out = scratch + 0x520;
                memory.write<uint32_t>(out, 0);
                num("vm_map 16 KB at 16 KB",
                    call("_vm_map", {0, out, 0x4000, 0x3fff, 1, 0, 0, 0, 3, 7, 1}));
                const uint32_t got = memory.read<uint32_t>(out);
                num("...aligned", got && (got & 0x3fff) == 0);
                num("...and writable", got && memory.isWritable(got) && memory.isWritable(got + 0x3fff));
            }
            // A stream inflated, reset with inflateReset2 -- the window's
            // bits changed in the same call -- and inflated again. A guest can
            // reset between the files it reads that way.
            {
                const char plain[] = "the same words, twice over, twice over";
                Bytef packed[128];
                uLongf packed_len = sizeof packed;
                compress(packed, &packed_len, reinterpret_cast<const Bytef*>(plain), sizeof plain);
                const uint32_t in = scratch + 0x5a0, out = scratch + 0x620, zs = scratch + 0x6a0;
                const uint32_t ver = put(scratch + 0x700, ZLIB_VERSION);
                memcpy(memory.host(in), packed, packed_len);
                memset(memory.host(zs), 0, 56);
                auto once = [&]() -> bool {
                    memory.write<uint32_t>(zs + 0, in);
                    memory.write<uint32_t>(zs + 4, static_cast<uint32_t>(packed_len));
                    memory.write<uint32_t>(zs + 12, out);
                    memory.write<uint32_t>(zs + 16, 64);
                    memset(memory.host(out), 0, 64);
                    const uint32_t rc = call("_inflate", {zs, Z_FINISH});
                    return rc == Z_STREAM_END &&
                           memcmp(memory.host(out), plain, sizeof plain) == 0;
                };
                call("_inflateInit2_", {zs, 15, ver, 56});
                const bool first = once();
                const uint32_t reset = call("_inflateReset2", {zs, 15 + 32});
                const bool second = once();
                call("_inflateEnd", {zs});
                num("inflateReset2 resets", first && reset == Z_OK && second);
                // total_out set to zero before each call, and read after it
                // as what that call produced: 20 bytes into a 20-byte room,
                // then the other 19 -- not 39, the stream's own count.
                call("_inflateInit2_", {zs, 15, ver, 56});
                memory.write<uint32_t>(zs + 0, in);
                memory.write<uint32_t>(zs + 4, static_cast<uint32_t>(packed_len));
                uint32_t each[2] = {};
                for (uint32_t& got : each) {
                    memory.write<uint32_t>(zs + 12, out);
                    memory.write<uint32_t>(zs + 16, 20);
                    memory.write<uint32_t>(zs + 20, 0);  // total_out
                    call("_inflate", {zs, Z_NO_FLUSH});
                    got = memory.read<uint32_t>(zs + 20);
                }
                call("_inflateEnd", {zs});
                num("total_out zeroed, first", each[0]);
                num("...and the second", each[1]);
                // A z_stream moved by value. A zip reader rewinds an entry so:
                // a fresh stream is initialised in a local, the old one on
                // the heap is ended, and the local is memcpy()d over it. To
                // zlib the stream is its state pointer, wherever the struct
                // is, and the next inflate() of the copy is the new stream's.
                {
                    // Labels longer than num()'s column, which the reader
                    // of these lines splits on two spaces.
                    auto wide = [](const char* what, long v) {
                        printf("  %s  %ld\n", what, v);
                    };
                    const uint32_t tmp = scratch + 0x720;
                    memset(memory.host(zs), 0, 56);
                    memset(memory.host(tmp), 0, 56);
                    call("_inflateInit2_", {zs, 15, ver, 56});
                    // Part of the old stream read, as a font's tag is before
                    // the seek back to its start.
                    memory.write<uint32_t>(zs + 0, in);
                    memory.write<uint32_t>(zs + 4, static_cast<uint32_t>(packed_len));
                    memory.write<uint32_t>(zs + 12, out);
                    memory.write<uint32_t>(zs + 16, 4);
                    call("_inflate", {zs, Z_NO_FLUSH});
                    const uint32_t old_state = memory.read<uint32_t>(zs + 28);
                    const uint32_t init = call("_inflateInit2_", {tmp, 15, ver, 56});
                    const uint32_t new_state = memory.read<uint32_t>(tmp + 28);
                    const uint32_t ended = call("_inflateEnd", {zs});
                    wide("an init gives a stream a state of its own",
                        init == Z_OK && old_state && new_state && old_state != new_state);
                    wide("inflateEnd clears the state",
                        ended == Z_OK && memory.read<uint32_t>(zs + 28) == 0);
                    memcpy(memory.host(zs), memory.host(tmp), 56);
                    wide("a z_stream moved by memcpy inflates", once());
                    // inflateCopy makes a second stream: ending the copy
                    // leaves the first one working, and ending each ends it
                    // once.
                    const uint32_t dup = scratch + 0x760;
                    memset(memory.host(dup), 0, 56);
                    call("_inflateReset", {zs});
                    const uint32_t copied = call("_inflateCopy", {dup, zs});
                    const bool own = memory.read<uint32_t>(dup + 28) &&
                                     memory.read<uint32_t>(dup + 28) != memory.read<uint32_t>(zs + 28);
                    const uint32_t end_dup = call("_inflateEnd", {dup});
                    wide("inflateCopy's copy is a stream of its own",
                        copied == Z_OK && own && end_dup == Z_OK && once());
                    const uint32_t end1 = call("_inflateEnd", {zs});
                    const uint32_t end2 = call("_inflateEnd", {zs});
                    // And the local it was moved out of still names the state
                    // that has just been ended: not a stream any more.
                    const uint32_t end_tmp = call("_inflateEnd", {tmp});
                    wide("a stream is ended once",
                        end1 == Z_OK && end2 == static_cast<uint32_t>(Z_STREAM_ERROR) &&
                            end_tmp == static_cast<uint32_t>(Z_STREAM_ERROR));
                    // deflate the same way: initialised in one place, moved,
                    // and used where it was moved to.
                    memset(memory.host(tmp), 0, 56);
                    memset(memory.host(zs), 0, 56);
                    const uint32_t dinit = call("_deflateInit_", {tmp, 6, ver, 56});
                    memcpy(memory.host(zs), memory.host(tmp), 56);
                    const uint32_t raw = scratch + 0x7a0, comp = scratch + 0x800;
                    memcpy(memory.host(raw), plain, sizeof plain);
                    memory.write<uint32_t>(zs + 0, raw);
                    memory.write<uint32_t>(zs + 4, sizeof plain);
                    memory.write<uint32_t>(zs + 12, comp);
                    memory.write<uint32_t>(zs + 16, 128);
                    const uint32_t drc = call("_deflate", {zs, Z_FINISH});
                    uLongf back_len = 64;
                    Bytef back[64] = {};
                    const bool round =
                        uncompress(back, &back_len, memory.host(comp),
                                   memory.read<uint32_t>(zs + 20)) == Z_OK &&
                        back_len == sizeof plain && memcmp(back, plain, sizeof plain) == 0;
                    wide("a z_stream moved by memcpy deflates",
                        dinit == Z_OK && drc == Z_STREAM_END && round &&
                            call("_deflateEnd", {zs}) == Z_OK);
                }
            }
            // What each init makes and takes. The short forms are the zlib
            // format in both directions -- a header that starts 0x78 and an
            // adler32 at the end -- and the long forms are whatever window
            // the guest names: -15 the raw data, 31 gzip, and for inflate 47
            // either wrapper. A guest that saves with deflateInit_ and reads
            // back with inflateInit_ needs the first pair to agree.
            {
                const char plain[] = "saved in one place and read back in another, another, another";
                const uint32_t block = call("_malloc", {0x800});
                const uint32_t in = block, packed = block + 0x100, out = block + 0x300,
                               zs = block + 0x500, ver = put(block + 0x580, ZLIB_VERSION);
                memcpy(memory.host(in), plain, sizeof plain);
                // Deflated in the guest's stream at `zs`, already initialised:
                // how many bytes came out, or 0.
                auto deflated = [&]() -> uint32_t {
                    memory.write<uint32_t>(zs + 0, in);
                    memory.write<uint32_t>(zs + 4, sizeof plain);
                    memory.write<uint32_t>(zs + 12, packed);
                    memory.write<uint32_t>(zs + 16, 0x200);
                    memset(memory.host(packed), 0, 0x200);
                    const uint32_t rc = call("_deflate", {zs, Z_FINISH});
                    const uint32_t n = memory.read<uint32_t>(zs + 20);
                    call("_deflateEnd", {zs});
                    return rc == Z_STREAM_END ? n : 0;
                };
                // The same for inflate, of `n` bytes at `from`: whether the
                // words came back.
                auto inflated = [&](uint32_t from, uint32_t n) -> bool {
                    memory.write<uint32_t>(zs + 0, from);
                    memory.write<uint32_t>(zs + 4, n);
                    memory.write<uint32_t>(zs + 12, out);
                    memory.write<uint32_t>(zs + 16, 0x200);
                    memset(memory.host(out), 0, 0x200);
                    const uint32_t rc = call("_inflate", {zs, Z_FINISH});
                    const bool same = rc == Z_STREAM_END &&
                                      memory.read<uint32_t>(zs + 20) == sizeof plain &&
                                      memcmp(memory.host(out), plain, sizeof plain) == 0;
                    call("_inflateEnd", {zs});
                    return same;
                };
                auto zero = [&] { memset(memory.host(zs), 0, 56); };

                zero();
                num("deflateInit_ answers", call("_deflateInit_", {zs, static_cast<uint32_t>(-1), ver, 56}));
                // What the bound is for the stream as it was set up; the
                // host's own for the same settings.
                {
                    z_stream h{};
                    deflateInit(&h, Z_DEFAULT_COMPRESSION);
                    num("deflateBound is zlib's",
                        call("_deflateBound", {zs, sizeof plain}) == deflateBound(&h, sizeof plain));
                    deflateEnd(&h);
                }
                const uint32_t n = deflated();
                num("deflateInit_ makes zlib",
                    n > 6 && memory.read<uint8_t>(packed) == 0x78 &&
                        (memory.read<uint8_t>(packed) * 256u + memory.read<uint8_t>(packed + 1)) % 31 == 0);
                {
                    Bytef back[128] = {};
                    uLongf back_len = sizeof back;
                    const int rc = uncompress(back, &back_len, memory.host(packed), n);
                    num("...host uncompress takes it",
                        rc == Z_OK && back_len == sizeof plain &&
                            memcmp(back, plain, sizeof plain) == 0);
                }
                zero();
                call("_inflateInit_", {zs, ver, 56});
                num("...and guest inflateInit_", inflated(packed, n));
                // The raw data is not the zlib format, and inflateInit_ says so.
                zero();
                call("_deflateInit2_", {zs, 6, Z_DEFLATED, static_cast<uint32_t>(-15), 8, 0, ver, 56});
                const uint32_t raw = deflated();
                num("deflateInit2_ -15 makes raw",
                    raw > 0 && raw + 6 == n && memory.read<uint8_t>(packed) != 0x78);
                const uint32_t raw_at = block + 0x600;
                memcpy(memory.host(raw_at), memory.host(packed), raw);
                zero();
                call("_inflateInit2_", {zs, static_cast<uint32_t>(-15), ver, 56});
                num("...inflateInit2_ -15 takes", inflated(raw_at, raw));
                zero();
                call("_inflateInit_", {zs, ver, 56});
                num("...and inflateInit_ does not", inflated(raw_at, raw));
                zero();
                call("_deflateInit2_", {zs, 6, Z_DEFLATED, 31, 8, 0, ver, 56});
                const uint32_t gz = deflated();
                num("deflateInit2_ 31 makes gzip",
                    gz > 18 && memory.read<uint8_t>(packed) == 0x1f &&
                        memory.read<uint8_t>(packed + 1) == 0x8b);
                const uint32_t gz_at = block + 0x700;
                memcpy(memory.host(gz_at), memory.host(packed), gz);
                zero();
                call("_inflateInit2_", {zs, 31, ver, 56});
                num("...inflateInit2_ 31 takes", inflated(gz_at, gz));
                // 32 more: the wrapper is read off the data.
                zero();
                call("_inflateInit2_", {zs, 47, ver, 56});
                num("inflateInit2_ 47 takes gzip", inflated(gz_at, gz));
                zero();
                call("_deflateInit_", {zs, 9, ver, 56});
                const uint32_t again = deflated();
                zero();
                call("_inflateInit2_", {zs, 47, ver, 56});
                num("...and 47 takes zlib", inflated(packed, again));
                // A stream of one kind is not the other's: each call answers
                // Z_STREAM_ERROR, and the end frees it as what it is.
                zero();
                call("_deflateInit_", {zs, 6, ver, 56});
                num("inflate of a deflate stream", call("_inflate", {zs, Z_FINISH}));
                num("...deflateEnd ends it", call("_deflateEnd", {zs}));
                // A z_stream of another size, or a header of another major
                // version, is refused before anything is made.
                zero();
                num("inflateInit_, another size", call("_inflateInit_", {zs, ver, 112}));
                num("...and another version",
                    call("_inflateInit_", {zs, put(block + 0x5a0, "2.0"), 56}));
                // One-shot: compress is the zlib format too.
                {
                    const uint32_t len_p = block + 0x5c0;
                    memory.write<uint32_t>(len_p, 0x200);
                    const uint32_t rc = call("_compress", {packed, len_p, in, sizeof plain});
                    const uint32_t cn = memory.read<uint32_t>(len_p);
                    zero();
                    call("_inflateInit_", {zs, ver, 56});
                    num("compress, then inflateInit_", rc == Z_OK && inflated(packed, cn));
                }
                call("_free", {block});
            }
            // A large malloc starts on a page, as iOS's did: a guest can
            // put its arena at p + 0x1000 + (p & 0xfff) inside a block of
            // 1 MB + 0x1010. A small one keeps its 16-byte alignment, and the
            // bytes in front of a page go back on the free list rather than
            // into the next block.
            {
                const uint32_t small = call("_malloc", {48});
                const uint32_t big = call("_malloc", {0x101010});
                const uint32_t after = call("_malloc", {4096});
                num("large malloc on a page (0)", big & 0xfff);
                num("small malloc 16-aligned (0)", small & 0xf);
                num("next block past the large (1)",
                    after >= big + 0x101010 || after + 4096 <= big ? 1 : 0);
                const std::string books = bridge.libc().heap().selfCheck();
                num("heap has no overlaps (1)",
                    books.find(" 0 overlaps") != std::string::npos ? 1 : 0);
                call("_free", {after});
                call("_free", {big});
                call("_free", {small});
            }
            // A block is as big as the device made it: 16-byte steps to 496,
            // 512-byte steps to 15 KB, pages past that. A guest's TBXML can
            // write its hundred-and-first element 32 bytes past a 3200-byte
            // array, which the phone's 3584-byte block took in its slack; the
            // next block -- the attribute array -- has to start past it here
            // too.
            {
                const uint32_t tiny = call("_malloc", {100});
                const uint32_t elements = call("_calloc", {1, 3200});
                const uint32_t attributes = call("_calloc", {100, 12});
                const uint32_t edge = call("_malloc", {15361});
                num("malloc_size of 100 (112)", call("_malloc_size", {tiny}));
                num("malloc_size of 3200 (3584)", call("_malloc_size", {elements}));
                num("...next block past slack (1)",
                    attributes >= elements + 3584 || attributes + 1200 <= elements ? 1 : 0);
                num("good_size of 3200 (3584)", call("_malloc_good_size", {3200}));
                num("malloc_size 15361 (16384)", call("_malloc_size", {edge}));
                num("...and starts on one (0)", edge & 0xfff);
                call("_free", {edge});
                call("_free", {attributes});
                call("_free", {elements});
                call("_free", {tiny});
            }
            // And calloc clears that slack, as the device's zones do: TBXML
            // reads its 101st element's unwritten fields as null. A block of
            // the same size dirtied to its end and freed with the hold-back
            // off, so the calloc after it is handed the same bytes.
            {
                const uint64_t budget = ios32::quarantineBudget();
                ios32::setQuarantineBudget(0);
                const uint32_t dirty = call("_malloc", {3200});
                if (dirty) memset(memory.host(dirty), 0xAB, 3584);
                call("_free", {dirty});
                const uint32_t again = call("_calloc", {1, 3200});
                uint32_t nonzero = 0;
                for (uint32_t o = 3200; again && o < 3584; ++o)
                    nonzero += memory.read<uint8_t>(again + o) != 0;
                num("calloc reused it (1)", dirty && again == dirty ? 1 : 0);
                num("...slack left dirty (0)", nonzero);
                call("_free", {again});
                ios32::setQuarantineBudget(budget);
            }
            // And a block is its class's size wherever it lands. A hole
            // sixteen bytes larger than the block cut from it used to be
            // handed out whole, so malloc_size answered a size no device's
            // block had; the sixteen stay free now, and go back into the
            // hole when the block does. In a heap of this section's own, so
            // that the holes are the ones made here: a block of 3584 and a
            // tiny one of 16 freed side by side are a hole of 3600, and a
            // 3200-byte request is a block of 3584.
            {
                const uint32_t arena = 0xC0080000u, arena_size = 0x10000u;
                if (!memory.mapRange(arena, arena_size, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                const uint64_t budget = ios32::quarantineBudget();
                ios32::setQuarantineBudget(0);
                GuestHeap own;
                own.init(&memory, arena, arena_size);
                const uint32_t a = own.alloc(3584), b = own.alloc(16);
                const uint32_t wall = own.alloc(1);
                own.free(a);
                own.free(b);
                const uint32_t fit = own.alloc(3200);
                num("3200 in a hole 16 over (3584)", own.blockSize(fit));
                num("...and in that hole (1)", fit && fit == a ? 1 : 0);
                // Grown into a free neighbour that is sixteen bytes more than
                // the growth: 512 and 16 for a block of 1024 grown to 1536.
                // The small block starts on 512 and leaves 480 bytes in front
                // of itself, and a tiny block goes to the smallest hole there
                // is, so the two holes there are -- the sixteen over and the
                // 480 -- are filled first, and the tiny one after the 512 is
                // where it is asked.
                const uint32_t x = own.alloc(1000);
                const uint32_t f1 = own.alloc(16), f2 = own.alloc(480);
                const uint32_t y = own.alloc(512), z = own.alloc(16);
                const uint32_t wall2 = own.alloc(1);
                own.free(y);
                own.free(z);
                const uint32_t grown = own.realloc(x, 1500);
                num("1500 grown, 16 over (1536)", own.blockSize(grown));
                num("...and where it was (1)", grown && grown == x && z == y + 512 ? 1 : 0);
                // The sixteen rejoin their hole: the two blocks fit again
                // where they were.
                own.free(f1);
                own.free(f2);
                own.free(fit);
                const uint32_t a2 = own.alloc(3584), b2 = own.alloc(16);
                num("...the 16 rejoin the hole (1)", a2 == a && b2 == b ? 1 : 0);
                num("...and nothing overlaps (1)",
                    own.selfCheck().find(" 0 overlaps") != std::string::npos ? 1 : 0);
                (void)wall;
                (void)wall2;
                ios32::setQuarantineBudget(budget);
            }
            // The heap as an iPhone 5 on iOS 9.0.2 answered devprobe's malloc
            // cases (tools/devprobe/cases/libc_malloc.m, libc.malloc.*), as
            // the guest asks: malloc_size and malloc_good_size of every size
            // the sweep asks, as runs of one block; where each block starts;
            // how far apart sixteen blocks asked one after another are; what
            // realloc keeps, cuts down and moves; what posix_memalign and
            // valloc make; malloc(0); and the default zone's name.
            // tests/checks/probes_libc.py holds each row to that run's answer.
            {
                auto said = [&](const char* what, const std::string& v) {
                    printf("  %-30s \"%s\"\n", what, v.c_str());
                };
                auto sweep = [](uint32_t i) -> uint32_t {
                    static const uint32_t large[16] = {65552,  81920,  98304,  131072, 131073, 196608,
                                                       262144, 262145, 393216, 524288, 524289, 786432,
                                                       1048575, 1048576, 1048577, 0x101010};
                    if (i <= 1024) return i;
                    i -= 1025;
                    if (i < (65536 - 1024) / 16) return 1040 + 16 * i;
                    return large[i - (65536 - 1024) / 16];
                };
                const uint32_t count = 1025 + (65536 - 1024) / 16 + 16;
                std::string runs;
                uint32_t first = 0, last = 0, got0 = 0, good0 = 0, off_boundary = 0;
                bool open = false;
                auto close = [&] {
                    if (!open) return;
                    char one[64];
                    snprintf(one, sizeof one, "%s%u-%u:%d,%d", runs.empty() ? "" : " ", first, last,
                             static_cast<int>(got0 - first), static_cast<int>(good0 - first));
                    runs += one;
                    open = false;
                };
                for (uint32_t i = 0; i < count; ++i) {
                    const uint32_t n = sweep(i);
                    uint32_t p[4];
                    for (uint32_t& one : p) one = call("_malloc", {n});
                    const uint32_t got = call("_malloc_size", {p[0]});
                    const uint32_t good = call("_malloc_good_size", {n});
                    const uint32_t boundary = n <= 496 ? 16u : n <= 15360 ? 512u : 4096u;
                    for (uint32_t one : p) off_boundary += !one || (one & (boundary - 1)) ? 1 : 0;
                    for (uint32_t one : p) call("_free", {one});
                    if (open && got == got0 && good == good0) {
                        last = n;
                        continue;
                    }
                    close();
                    first = last = n;
                    got0 = got;
                    good0 = good;
                    open = true;
                }
                close();
                said("device malloc sizes", runs);
                num("device blocks off boundary", off_boundary);

                // In a heap of its own, so that what is next to what is the
                // requests' doing alone. The tiny sizes the device scattered
                // over the holes its own frameworks had left are not asked.
                const uint32_t arena = 0xC2000000u, arena_size = 0x00400000u;
                if (!memory.mapRange(arena, arena_size, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
                GuestHeap own;
                own.init(&memory, arena, arena_size);
                std::string apart;
                for (uint32_t n : {496u, 497u, 512u, 1000u, 1024u, 4096u, 15360u, 15361u, 16384u, 65536u}) {
                    uint32_t p[16];
                    for (uint32_t& one : p) one = own.alloc(n);
                    std::map<int64_t, int> seen;
                    for (int k = 0; k < 15; ++k) ++seen[static_cast<int64_t>(p[k + 1]) - p[k]];
                    int64_t mode = 0;
                    int most = 0;
                    for (const auto& [d, c] : seen)
                        if (c > most) { most = c; mode = d; }
                    for (uint32_t one : p) own.free(one);
                    apart += (apart.empty() ? "" : " ") + std::to_string(n) + ":" + std::to_string(mode);
                }
                said("device neighbours", apart);

                std::string grown;
                for (uint32_t n : {1u, 17u, 100u, 500u, 1000u, 5000u, 20000u, 100000u}) {
                    const uint32_t p = call("_malloc", {n});
                    const uint32_t block = call("_malloc_size", {p});
                    const uint32_t q = call("_realloc", {p, block});
                    const uint32_t r = call("_realloc", {q, n > 1 ? n / 2 : 1});
                    const uint32_t at_half = call("_malloc_size", {r});
                    const uint32_t t = call("_realloc", {r, 1});
                    const uint32_t at_one = call("_malloc_size", {t});
                    call("_free", {t});
                    char one[96];
                    snprintf(one, sizeof one, "%s%u:%u,%d,%d,%u,%d,%u", grown.empty() ? "" : " ", n, block,
                             q == p, r == q, at_half, t == r, at_one);
                    grown += one;
                }
                said("device realloc", grown);

                const uint32_t out = scratch + 0x7f00;
                std::string aligned;
                for (uint32_t al : {2u, 3u, 4u, 8u, 16u, 32u, 64u, 128u, 512u, 4096u, 16384u, 65536u}) {
                    for (uint32_t n : {1u, 100u, 5000u}) {
                        memory.write<uint32_t>(out, 1);
                        const uint32_t rc = call("_posix_memalign", {out, al, n});
                        const uint32_t p = memory.read<uint32_t>(out);
                        const bool got = rc == 0 && p && p != 1;
                        char one[64];
                        snprintf(one, sizeof one, "%s%u,%u:%u,%u,%d", aligned.empty() ? "" : " ", al, n, rc,
                                 got ? call("_malloc_size", {p}) : 0u, got && !(p & (al - 1)));
                        aligned += one;
                        if (got) call("_free", {p});
                    }
                }
                said("device posix_memalign", aligned);
                std::string paged;
                for (uint32_t n : {1u, 100u, 4096u, 5000u}) {
                    const uint32_t p = call("_valloc", {n});
                    char one[48];
                    snprintf(one, sizeof one, "%s%u:%u,%d", paged.empty() ? "" : " ", n,
                             p ? call("_malloc_size", {p}) : 0u, p && !(p & 0xfff));
                    paged += one;
                    if (p) call("_free", {p});
                }
                said("device valloc", paged);
                const uint32_t none = call("_malloc", {0});
                num("device malloc(0) size", call("_malloc_size", {none}));
                call("_free", {none});
                num("device malloc_good_size(0)", call("_malloc_good_size", {0}));
                const uint32_t zone = call("_malloc_default_zone", {});
                const uint32_t name = call("_malloc_get_zone_name", {zone});
                said("device default zone's name",
                     name ? reinterpret_cast<const char*>(memory.host(name)) : "(null)");
            }
            // getifaddrs: every interface that broadcasts names where to. A
            // game finding its peers sends there, and one hands the
            // address to inet_ntoa without looking.
            // (After the blocks above, which ask how big a block is and where
            // the next one starts: how many blocks this list takes is how many
            // interfaces the host has today, and the holes it leaves moved
            // their answers with it.)
            {
                const uint32_t out = scratch + 0x540;
                memory.write<uint32_t>(out, 0);
                call("_getifaddrs", {out});
                uint32_t broadcasting = 0, named = 0, links = 0, with_data = 0;
                bool en0_link = false;
                for (uint32_t node = memory.read<uint32_t>(out), n = 0; node && n < 64;
                     node = memory.read<uint32_t>(node), ++n) {
                    const uint32_t sa = memory.read<uint32_t>(node + 12);
                    const uint8_t family = sa ? memory.read<uint8_t>(sa + 1) : 0;
                    // en0's link-layer entry, with the address iOS gives
                    // everybody: a guest can read its MAC out of it.
                    if (family == AF_LINK) {
                        // ...and its if_data, as every link entry has on
                        // Darwin: a guest adds up ifi_ibytes and ifi_obytes
                        // through ifa_data without asking whether it is null.
                        // An MTU says the struct was filled in; the counters
                        // say nothing of the host's traffic.
                        ++links;
                        const uint32_t data = memory.read<uint32_t>(node + 24);
                        if (data && memory.isMapped(data) && memory.isMapped(data + 95) &&
                            memory.read<uint32_t>(data + 8) != 0 &&
                            memory.read<uint32_t>(data + 40) == 0 &&
                            memory.read<uint32_t>(data + 44) == 0)
                            ++with_data;
                        const uint32_t name = memory.read<uint32_t>(node + 4);
                        const uint8_t nlen = memory.read<uint8_t>(sa + 5);
                        if (name && !strcmp(reinterpret_cast<const char*>(memory.host(name)), "en0") &&
                            memory.read<uint8_t>(sa + 6) == 6 && memory.read<uint8_t>(sa + 8 + nlen) == 2)
                            en0_link = true;
                        continue;
                    }
                    if (family != AF_INET) continue;
                    if (!(memory.read<uint32_t>(node + 8) & IFF_BROADCAST)) continue;
                    ++broadcasting;
                    const uint32_t dst = memory.read<uint32_t>(node + 20);
                    if (dst && memory.read<uint8_t>(dst + 1) == AF_INET) ++named;
                }
                num("getifaddrs broadcast is set",
                    broadcasting == named);
                num("getifaddrs en0 link address", en0_link);
                num("getifaddrs link has if_data", links > 0 && with_data == links);
                if (uint32_t head = memory.read<uint32_t>(out)) call("_freeifaddrs", {head});
            }
            // SIOCGIFCONF, the older way to the same list, as a 32-bit caller
            // spells it. A guest's metrics agent can walk it for AF_LINK
            // records and raised on every beacon when it was refused.
            {
                const uint32_t fd = call("_socket", {AF_INET, SOCK_DGRAM, 0});
                const uint32_t ifc = scratch + 0x560;
                const uint32_t buf = call("_malloc", {1024});
                memory.write<uint32_t>(ifc, 1024);
                memory.write<uint32_t>(ifc + 4, buf);
                const uint32_t rc = call("_ioctl", {fd, 0xC0086924u, ifc});
                const uint32_t len = memory.read<uint32_t>(ifc);
                bool en0_link = false;
                for (uint32_t at = 0; buf && rc == 0 && at + 32 <= len && at < 1024;) {
                    const uint32_t rec = buf + at;
                    const uint8_t sa_len = memory.read<uint8_t>(rec + 16);
                    const uint8_t family = memory.read<uint8_t>(rec + 17);
                    const uint8_t nlen = memory.read<uint8_t>(rec + 21);
                    if (family == AF_LINK &&
                        !strncmp(reinterpret_cast<const char*>(memory.host(rec)), "en0", 16) &&
                        memory.read<uint8_t>(rec + 22) == 6 && memory.read<uint8_t>(rec + 24 + nlen) == 2)
                        en0_link = true;
                    at += 16 + (sa_len > 16 ? sa_len : 16);
                }
                num("SIOCGIFCONF answers", rc == 0 && len > 0 && len <= 1024);
                num("SIOCGIFCONF en0 link address", en0_link);
                call("_free", {buf});
                call("_close", {fd});
            }
            // A zone the guest built, offered to a list there is none of: both
            // answered, and "every string shim answered" is what says so.
            call("_malloc_zone_register", {scratch + 0x500});
            call("_malloc_zone_unregister", {scratch + 0x500});
            // notify(3)'s deliveries to somewhere of the caller's choosing: a
            // descriptor that is open and never readable, a port name, and a
            // signal, each with a token.
            {
                const uint32_t name = put(scratch + 0x480, "com.example.x");
                const uint32_t where = scratch + 0x4c0, tok = scratch + 0x4c4;
                memory.write<uint32_t>(where, 0);
                memory.write<uint32_t>(tok, 0);
                num("notify fd registers", call("_notify_register_file_descriptor",
                                                {name, where, 0, tok}));
                const int fd = static_cast<int>(memory.read<uint32_t>(where));
                pollfd pfd{fd, POLLIN, 0};
                num("...an open descriptor", fcntl(fd, F_GETFD) != -1);
                num("...that is not readable", poll(&pfd, 1, 0) == 0);
                num("...and a token", memory.read<uint32_t>(tok) != 0);
                memory.write<uint32_t>(where, 0);
                num("notify port registers", call("_notify_register_mach_port",
                                                  {name, where, 0, tok}));
                num("...with a name", memory.read<uint32_t>(where) != 0);
                num("notify signal registers", call("_notify_register_signal",
                                                    {name, 30, tok}));
            }

            // Past the 4096 bytes the copy once stopped at: the read goes on
            // to the terminator.
            memset(memory.host(big), 'q', 5000);
            memory.write<uint8_t>(big + 5000, 0);
            num("strcspn past 4096 bytes", call("_strcspn", {big, put(dst, "Z")}));
            num("strcmp of a run and its tail", call("_strcmp", {big, big + 1}));

            // No terminator before the end of the region: the one case the
            // copy exists for, and the only one that still makes one.
            const uint32_t tail = scratch + span - 8;
            memset(memory.host(tail), 'z', 8);
            num("strlen at the region end", call("_strlen", {tail}));
            num("strcmp unterminated/zzzzzzzz",
                call("_strcmp", {tail, put(dst, "zzzzzzzz")}));
            num("strcmp unterminated/zzzzzzz",
                call("_strcmp", {tail, put(dst, "zzzzzzz")}));

            put(dst, "alpha");
            call("_strcpy", {dst + 8, dst});
            text("strcpy", dst + 8);
            // Source and destination in the same string. The copy made this
            // behave as if the source were read whole first, and it still must.
            put(dst, "abcdef");
            call("_strcpy", {dst + 1, dst});
            text("strcpy onto its own source", dst);
            put(dst, "abcdef");
            call("_strncpy", {dst + 8, dst, 9});
            printf("  %-30s \"%s\" then %d %d %d\n", "strncpy pads to n",
                   reinterpret_cast<const char*>(memory.host(dst + 8)),
                   memory.read<uint8_t>(dst + 14), memory.read<uint8_t>(dst + 15),
                   memory.read<uint8_t>(dst + 16));
            put(dst, "ab");
            call("_strcat", {dst, s1});
            text("strcat", dst);
            put(dst, "ab");
            call("_strncat", {dst, put(s2, "cdef"), 2});
            text("strncat stops at n", dst);
            put(s2, "alpha");
            num("strlcpy needed length", call("_strlcpy", {dst, s2, 3}));
            text("strlcpy wrote", dst);

            uint32_t endp = scratch + 0x400;
            num("strtol -42abc",
                call("_strtol", {put(dst, "  -42abc"), endp, 10}));
            off("strtol stopped at", memory.read<uint32_t>(endp));
            num("atoi 123", call("_atoi", {put(dst, "123zz")}));

            // ---- the C++ string bridges
            //
            // A wrong answer here is silent in a way the C shims above are
            // not. Those hand back a pointer or a difference the guest checks
            // straight away; these hand back a length the guest then reads
            // that many characters with, and a position it then indexes with.
            // The two mistakes the shape of this bridge invites are a size
            // that is one short -- because the length lives in a header rather
            // than in the characters -- and an npos that comes back as the
            // host's 64-bit one narrowed, which is a position rather than a
            // miss. So every entry point that answers a size, an index or a
            // bool is here.
            hdr("C++ string bridges");
            const uint32_t obj = scratch + 0x3000, obj2 = scratch + 0x3010;
            const uint32_t arg = scratch + 0x3100;
            const uint32_t wobj = scratch + 0x3200, wout = scratch + 0x3210;
            const uint32_t warg = scratch + 0x3300;
            const uint32_t exc = scratch + 0x3400, exc2 = scratch + 0x3420;
            // The characters of a libstdc++ std::string: the object is one
            // pointer to them, with the length in the word twelve bytes in
            // front and the refcount in the word four bytes in front.
            auto gnu = [&](const char* what, uint32_t at) {
                const uint32_t data = memory.read<uint32_t>(at);
                printf("  %-30s \"%s\"\n", what,
                       data ? reinterpret_cast<const char*>(memory.host(data)) : "");
            };
            auto gnulen = [&](uint32_t at) {
                const uint32_t data = memory.read<uint32_t>(at);
                return data >= 12 ? memory.read<uint32_t>(data - 12) : 0u;
            };
            auto gnurefs = [&](uint32_t at) {
                const uint32_t data = memory.read<uint32_t>(at);
                return data >= 12 ? memory.read<uint32_t>(data - 4) : 0u;
            };

            memory.write<uint32_t>(obj, 0);
            call("__ZNSsC1EPKc", {obj, put(arg, "alpha")});
            gnu("string from a C string", obj);
            num("size", call("__ZNKSs4sizeEv", {obj}));
            num("length", call("__ZNKSs6lengthEv", {obj}));
            num("empty", call("__ZNKSs5emptyEv", {obj}));
            num("c_str is the data pointer",
                call("__ZNKSs5c_strEv", {obj}) == memory.read<uint32_t>(obj) ? 1 : 0);
            num("_M_iend is data plus size",
                call("__ZNKSs7_M_iendEv", {obj}) == memory.read<uint32_t>(obj) + 5 ? 1 : 0);
            // rbegin and rend answer a reverse_iterator, which comes back
            // through a buffer the caller passes first, the string second.
            {
                const uint32_t slot = scratch + 0x3020;
                memory.write<uint32_t>(slot, 0);
                call("__ZNKSs6rbeginEv", {slot, obj});
                num("const rbegin is the end",
                    memory.read<uint32_t>(slot) == memory.read<uint32_t>(obj) + 5 ? 1 : 0);
                memory.write<uint32_t>(slot, 0);
                call("__ZNKSs4rendEv", {slot, obj});
                num("const rend is the start",
                    memory.read<uint32_t>(slot) == memory.read<uint32_t>(obj) ? 1 : 0);
            }
            // The two answers a find can give. The miss is the one that
            // matters: npos is the largest 32-bit size_type and reads back as
            // -1, and a 64-bit npos narrowed would read back as -1 too -- so
            // the hit next to it is what says the position was not widened.
            num("find pha", call("__ZNKSs4findEPKcm", {obj, put(dst, "pha"), 0}));
            num("find zz is npos", call("__ZNKSs4findEPKcm", {obj, put(dst, "zz"), 0}));
            num("find from past the end",
                call("__ZNKSs4findEPKcm", {obj, put(dst, "a"), 9}));
            num("rfind a", call("__ZNKSs5rfindEPKcm", {obj, put(dst, "a"), 0xFFFFFFFFu}));
            num("find_last_of aeiou",
                call("__ZNKSs12find_last_ofEPKcmm", {obj, put(dst, "aeiou"), 0xFFFFFFFFu, 5}));
            num("find_last_of z is npos",
                call("__ZNKSs12find_last_ofEcm", {obj, 'z', 0xFFFFFFFFu}));
            // The const subscript answers the address of one character, so
            // what it is worth is the character there.
            num("const operator[] 3",
                memory.read<uint8_t>(call("__ZNKSsixEm", {obj, 3})));
            num("compare 1,3 with lph",
                call("__ZNKSs7compareEmmPKc", {obj, 1, 3, put(dst, "lph")}));
            num("compare 0,5 with alphb",
                call("__ZNKSs7compareEmmPKc", {obj, 0, 5, put(dst, "alphb")}));
            num("compare 0,2 with al then more",
                call("__ZNKSs7compareEmmPKc", {obj, 0, 2, put(dst, "alp")}));
            call("__ZNSspLEPKc", {obj, put(dst, "bet")});
            gnu("operator+= a C string", obj);
            call("__ZNSspLEc", {obj, '!'});
            gnu("operator+= a character", obj);
            num("size after two appends", gnulen(obj));
            call("__ZNSsaSEPKc", {obj, put(dst, "hello world")});
            gnu("operator= a C string", obj);
            call("__ZNSs6insertEmPKc", {obj, 5, put(dst, ",")});
            gnu("insert at 5", obj);
            call("__ZNSs7replaceEmmPKc", {obj, 0, 5, put(dst, "goodbye")});
            gnu("replace 0,5", obj);
            call("__ZNSs6resizeEm", {obj, 7});
            gnu("resize down to 7", obj);
            num("size after resize", gnulen(obj));
            // The mutable subscript unshares first and marks the
            // representation as handed out, which libstdc++ spells as a
            // refcount of -1. Nothing else in the family answers that way, so
            // it is the only evidence the leak really happened.
            call("__ZNSsixEm", {obj, 0});
            num("refcount after operator[]", gnurefs(obj));
            call("__ZNSs5clearEv", {obj});
            num("size after clear", gnulen(obj));
            num("empty after clear", call("__ZNKSs5emptyEv", {obj}));
            // replace over four iterators, which is five arguments: the fifth
            // arrives on the stack and the first two are addresses inside this
            // string's own characters rather than positions.
            memory.write<uint32_t>(obj, 0);
            call("__ZNSsC1EPKc", {obj, put(arg, "abcdef")});
            {
                const uint32_t data = memory.read<uint32_t>(obj);
                put(dst, "XY");
                call("__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_NS0_IPKcSsEES5_",
                     {obj, data + 1, data + 4, dst, dst + 2});
            }
            gnu("replace over iterators", obj);
            // A pair of iterators into some other string is the one thing this
            // may not accept: turned into a position it would be an enormous
            // offset, and the whole string would go.
            num("replace refuses stray iters",
                call("__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_NS0_IPKcSsEES5_",
                     {obj, scratch, scratch + 1, dst, dst + 2}) == 0xDEADBEEFu &&
                        declined
                    ? 1
                    : 0);

            // The same range replaced by the whole of another string, which
            // may be the string itself: read whole before anything is written.
            {
                const uint32_t mine = scratch + 0x3040, other = scratch + 0x3050;
                memory.write<uint32_t>(mine, 0);
                memory.write<uint32_t>(other, 0);
                call("__ZNSsC1EPKc", {mine, put(arg, "abcdef")});
                call("__ZNSsC1EPKc", {other, put(arg, "0123")});
                const char* its = "__ZNSs7replaceEN9__gnu_cxx17__normal_iteratorIPcSsEES2_RKSs";
                uint32_t data = memory.read<uint32_t>(mine);
                const uint32_t answered = call(its, {mine, data + 1, data + 4, other});
                gnu("replace(it, it, string)", mine);
                num("...answers the string", answered == mine ? 1 : 0);
                data = memory.read<uint32_t>(mine);
                call(its, {mine, data, data + 1, mine});
                gnu("...by the string itself", mine);
                call("__ZNSsD1Ev", {other});
                call("__ZNSsD1Ev", {mine});
            }

            // The representation, reached directly. _S_create answers a header
            // and nothing else -- no length, because its caller sets that once
            // it knows how much it copied -- and the capacity it writes has to
            // be the block that is really there.
            const uint32_t rep = call("__ZNSs4_Rep9_S_createEmmRKSaIcE", {5, 0, 0});
            num("_S_create capacity", memory.read<uint32_t>(rep + 4));
            num("_S_create refcount", memory.read<uint32_t>(rep + 8));
            num("_S_create doubles past old",
                memory.read<uint32_t>(call("__ZNSs4_Rep9_S_createEmmRKSaIcE", {8, 6, 0}) + 4));
            num("_M_refdata is rep plus 12",
                call("__ZNSs4_Rep10_M_refdataEv", {rep}) == rep + 12 ? 1 : 0);
            memcpy(memory.host(rep + 12), "abcde", 5);
            call("__ZNSs4_Rep26_M_set_length_and_sharableEm", {rep, 3});
            num("_M_set_length wrote a length", memory.read<uint32_t>(rep));
            num("_M_set_length terminated", memory.read<uint8_t>(rep + 15));
            // _M_dispose takes one owner away and frees only when the one it
            // took was the last. A count of two going in is the case where
            // nothing may be freed, and the only one that can be looked at
            // afterwards.
            memory.write<uint32_t>(rep + 8, 2);
            call("__ZNSs4_Rep10_M_disposeERKSaIcE", {rep, 0});
            num("_M_dispose kept a shared rep", memory.read<uint32_t>(rep + 8));
            put(dst, "0123456789");
            call("__ZNSs13_S_copy_charsEPcPKcS1_", {dst + 6, dst, dst + 4});
            text("_S_copy_chars", dst);
            // _M_copy, _M_move and _M_assign, the statics gcc 4.2's string does
            // its character work through: one character and several, a move
            // over its own source, and a count of nothing, which touches
            // neither address -- both are unmapped here.
            put(dst, "0123456789");
            call("__ZNSs7_M_copyEPcPKcm", {dst + 9, dst, 1});
            text("_M_copy of one", dst);
            call("__ZNSs7_M_copyEPcPKcm", {dst + 5, dst, 3});
            text("_M_copy of three", dst);
            call("__ZNSs7_M_moveEPcPKcm", {dst + 1, dst, 4});
            text("_M_move over itself", dst);
            call("__ZNSs9_M_assignEPcmc", {dst + 6, 3, 'x'});
            text("_M_assign of three", dst);
            call("__ZNSs9_M_assignEPcmc", {dst + 9, 1, 'y'});
            text("_M_assign of one", dst);
            call("__ZNSs7_M_copyEPcPKcm", {0x10, 0x20, 0});
            num("_M_copy of none is taken", declined ? 0 : 1);
            num("_M_copy from nowhere refused",
                call("__ZNSs7_M_copyEPcPKcm", {dst, 0x20, 2}) == 0xDEADBEEFu && declined ? 1 : 0);
            // _S_empty_rep() in a guest that imports the function and not the
            // storage, which is what this probe's image is: one address for
            // the whole session, a header that reads as empty, passed over by
            // _M_dispose, and still empty after a string that pointed at it
            // has been given characters of its own.
            {
                const uint32_t e1 = call("__ZNSs12_S_empty_repEv", {});
                const uint32_t e2 = call("__ZNSs12_S_empty_repEv", {});
                num("_S_empty_rep is one address",
                    !declined && e1 && e1 == e2 ? 1 : 0);
                auto header = [&] {
                    return memory.read<uint32_t>(e1) | memory.read<uint32_t>(e1 + 4) |
                           memory.read<uint32_t>(e1 + 8) | memory.read<uint8_t>(e1 + 12);
                };
                num("_S_empty_rep reads as empty", header());
                call("__ZNSs4_Rep10_M_disposeERKSaIcE", {e1, 0});
                memory.write<uint32_t>(obj2, e1 + 12);
                call("__ZNSsaSEPKc", {obj2, put(dst, "grown")});
                gnu("assigned over _S_empty_rep", obj2);
                num("_S_empty_rep left empty", header());
            }
            call("__ZNSs12_Alloc_hiderC1EPcRKSaIcE", {obj2, 0x1234, 0});
            num("_Alloc_hider stored it",
                memory.read<uint32_t>(obj2) == 0x1234 ? 1 : 0);
            call("__ZNKSs15_M_check_lengthEmmPKc", {obj, 0, 8, put(dst, "grow")});
            num("_M_check_length allows it", declined ? 0 : 1);

            // std::wstring. Lengths and capacities are in characters here and
            // not in bytes, so a length that is right in one unit and wrong in
            // the other is exactly the mistake this cannot make quietly.
            auto putw = [&](uint32_t at, const char* s) {
                uint32_t i = 0;
                for (; s[i]; ++i) memory.write<uint32_t>(at + i * 4, (uint8_t)s[i]);
                memory.write<uint32_t>(at + i * 4, 0);
                return at;
            };
            auto wtext = [&](const char* what, uint32_t at) {
                const uint32_t data = memory.read<uint32_t>(at);
                std::string out;
                for (uint32_t i = 0; data && i < memory.read<uint32_t>(data - 12); ++i)
                    out.push_back((char)memory.read<uint32_t>(data + i * 4));
                printf("  %-30s \"%s\"\n", what, out.c_str());
            };
            memory.write<uint32_t>(wobj, 0);
            call("__ZNSbIwSt11char_traitsIwESaIwEEC1EPKwRKS1_", {wobj, putw(warg, "wide")});
            wtext("wstring from wide characters", wobj);
            num("wstring length in characters", gnulen(wobj));
            call("__ZNSbIwSt11char_traitsIwESaIwEE6appendEPKwm", {wobj, putw(warg, "ning"), 4});
            wtext("wstring append", wobj);
            num("wstring length after append", gnulen(wobj));
            {
                // The wide statics: _S_copy_chars over the string's iterators,
                // const and not, and _M_copy, _M_move and _M_assign, each in
                // characters of four bytes.
                const char* W = "__ZNSbIwSt11char_traitsIwESaIwEE";
                const uint32_t run = scratch + 0x5000;
                auto wrun = [&](const char* what) {
                    std::string out;
                    for (uint32_t i = 0; memory.read<uint32_t>(run + i * 4); ++i)
                        out.push_back((char)memory.read<uint32_t>(run + i * 4));
                    printf("  %-30s \"%s\"\n", what, out.c_str());
                };
                auto wcall = [&](const char* rest, std::initializer_list<uint32_t> regs) {
                    return call((std::string(W) + rest).c_str(), regs);
                };
                putw(run, "0123456789");
                wcall("13_S_copy_charsEPwN9__gnu_cxx17__normal_iteratorIPKwS2_EES8_",
                      {run + 6 * 4, run, run + 4 * 4});
                wrun("wide _S_copy_chars, const its");
                wcall("13_S_copy_charsEPwN9__gnu_cxx17__normal_iteratorIS3_S2_EES6_",
                      {run, run + 8 * 4, run + 10 * 4});
                wrun("wide _S_copy_chars, iterators");
                wcall("7_M_copyEPwPKwm", {run + 9 * 4, run + 2 * 4, 1});
                wrun("wide _M_copy of one");
                wcall("7_M_copyEPwPKwm", {run + 2 * 4, run + 6 * 4, 3});
                wrun("wide _M_copy of three");
                wcall("7_M_moveEPwPKwm", {run + 1 * 4, run, 4});
                wrun("wide _M_move over itself");
                wcall("9_M_assignEPwmw", {run + 7 * 4, 2, 'x'});
                wrun("wide _M_assign of two");
            }
            {
                // A string of its own, so that the family below still reads the
                // one it built.
                const uint32_t one = scratch + 0x3240;
                memory.write<uint32_t>(one, 0);
                call("__ZNSbIwSt11char_traitsIwESaIwEEC1EPKwRKS1_", {one, putw(warg + 0x80, "wide")});
                call("__ZNSbIwSt11char_traitsIwESaIwEEaSEw", {one, 'Z'});
                wtext("wstring = one character", one);
            }
            num("wstring find n",
                call("__ZNKSbIwSt11char_traitsIwESaIwEE4findEwm", {wobj, 'n', 0}));
            num("wstring find q is npos",
                call("__ZNKSbIwSt11char_traitsIwESaIwEE4findEwm", {wobj, 'q', 0}));
            num("wstring find ning",
                call("__ZNKSbIwSt11char_traitsIwESaIwEE4findEPKwmm",
                     {wobj, putw(warg, "ning"), 0, 4}));
            num("wstring compare equal",
                call("__ZNKSbIwSt11char_traitsIwESaIwEE7compareEPKw",
                     {wobj, putw(warg, "widening")}));
            num("wstring compare shorter",
                call("__ZNKSbIwSt11char_traitsIwESaIwEE7compareEPKw",
                     {wobj, putw(warg, "widen")}));
            memory.write<uint32_t>(wout, 0);
            call("__ZNKSbIwSt11char_traitsIwESaIwEE6substrEmm", {wout, wobj, 5, 3});
            wtext("wstring substr", wout);
            num("wstring substr length", gnulen(wout));
            call("__ZNSbIwSt11char_traitsIwESaIwEED2Ev", {wout});
            // The rest of it, as the 1,346-app survey found apps reaching it:
            // what reads, what hands out a pointer, what edits, the iterator
            // forms, swap and the default constructor.
            {
                const char* W = "__ZNSbIwSt11char_traitsIwESaIwEE";
                const char* K = "__ZNKSbIwSt11char_traitsIwESaIwEE";
                auto w = [&](const char* base, const char* rest) { return std::string(base) + rest; };
                const char* IT = "EN9__gnu_cxx17__normal_iteratorIPwS2_EE";
                num("wstring length via length()", call(w(K, "6lengthEv").c_str(), {wobj}));
                num("wstring empty()", call(w(K, "5emptyEv").c_str(), {wobj}));
                num("wstring _M_iend is the end",
                    call(w(K, "7_M_iendEv").c_str(), {wobj}) ==
                            memory.read<uint32_t>(wobj) + 4 * gnulen(wobj)
                        ? 1
                        : 0);
                {
                    const uint32_t slot = scratch + 0x3220;
                    memory.write<uint32_t>(slot, 0);
                    call(w(K, "6rbeginEv").c_str(), {slot, wobj});
                    num("wstring const rbegin is end",
                        memory.read<uint32_t>(slot) == memory.read<uint32_t>(wobj) + 4 * gnulen(wobj) ? 1 : 0);
                    memory.write<uint32_t>(slot, 0);
                    call(w(W, "4rendEv").c_str(), {slot, wobj});
                    num("wstring rend is the start",
                        memory.read<uint32_t>(slot) == memory.read<uint32_t>(wobj) ? 1 : 0);
                    num("wstring rend leaves it leaked",
                        (int32_t)memory.read<uint32_t>(memory.read<uint32_t>(wobj) - 4) == -1);
                }
                const uint32_t at2 = call(w(W, "ixEm").c_str(), {wobj, 2});
                num("wstring [2] is the d", memory.read<uint32_t>(at2) == 'd');
                num("...and leaves it leaked", (int32_t)memory.read<uint32_t>(memory.read<uint32_t>(wobj) - 4) == -1);
                call(w(W, "pLEw").c_str(), {wobj, 's'});
                wtext("wstring += s", wobj);
                const uint32_t d0 = memory.read<uint32_t>(wobj);
                const uint32_t it = call((w(W, "5erase") + IT).c_str(), {wobj, d0 + 4});
                wtext("wstring erase(begin + 1)", wobj);
                num("...answers an iterator at 1", it == memory.read<uint32_t>(wobj) + 4);
                call((w(W, "6insert") + IT + "w").c_str(), {wobj, memory.read<uint32_t>(wobj) + 4, 'I'});
                wtext("wstring insert(begin + 1, I)", wobj);
                call(w(W, "7replaceEmmPKw").c_str(), {wobj, 0, 2, putw(warg, "WI")});
                wtext("wstring replace(0, 2, WI)", wobj);
                const uint32_t d1 = memory.read<uint32_t>(wobj);
                call((w(W, "7replace") + IT + "S6_mw").c_str(), {wobj, d1, d1 + 8, 3, 'x'});
                wtext("wstring replace(it, it, 3, x)", wobj);
                const uint32_t wother = warg + 0x100;
                call(w(W, "C1Ev").c_str(), {wother});
                num("a default wstring is empty", gnulen(wother));
                call(w(W, "4swapERS2_").c_str(), {wobj, wother});
                num("swap moves them across", gnulen(wother));
                call(w(W, "5clearEv").c_str(), {wother});
                num("clear empties it", gnulen(wother));
                // A string filled a character at a time after a reserve():
                // each push_back goes where the last one ended, in the room
                // that is there, and none of them moves the string. Timed,
                // because the answer was always right and only the time was
                // not -- every character read the string out and wrote it
                // back, which for this many is tens of seconds.
                {
                    constexpr uint32_t kFilled = 70000;
                    call(w(W, "7reserveEm").c_str(), {wother, kFilled});
                    const uint32_t held = memory.read<uint32_t>(wother);
                    const std::string push = w(W, "9push_backEw");
                    const auto began = std::chrono::steady_clock::now();
                    for (uint32_t i = 0; i < kFilled; ++i) call(push.c_str(), {wother, 'a' + i % 26});
                    const double took = std::chrono::duration<double>(
                        std::chrono::steady_clock::now() - began).count();
                    const uint32_t d = memory.read<uint32_t>(wother);
                    num("push_back after reserve", gnulen(wother));
                    num("...stays in reserve's room", d == held);
                    num("...first, middle and last",
                        memory.read<uint32_t>(d) == 'a' &&
                            memory.read<uint32_t>(d + 30000 * 4) == 'a' + 30000 % 26 &&
                            memory.read<uint32_t>(d + (kFilled - 1) * 4) == 'a' + (kFilled - 1) % 26);
                    num("...then a terminator", memory.read<uint32_t>(d + kFilled * 4));
                    num("...in under five seconds", took < 5.0);
                    // A shared one is still copied before it is changed.
                    const uint32_t wcopy = warg + 0x500;
                    memory.write<uint32_t>(wcopy, 0);
                    call(w(W, "C1ERKS2_").c_str(), {wcopy, wother});
                    call(push.c_str(), {wcopy, '!'});
                    num("push_back to a copy: original", gnulen(wother));
                    num("...the copy is one longer", gnulen(wcopy));
                    num("...in its own representation", memory.read<uint32_t>(wcopy) != d);
                    // And one with no room left grows as it did.
                    const uint32_t wfull = warg + 0x510;
                    memory.write<uint32_t>(wfull, 0);
                    call(w(W, "C1EPKwRKS1_").c_str(), {wfull, putw(warg + 0x400, "full")});
                    call(push.c_str(), {wfull, '!'});
                    wtext("push_back to a full one", wfull);
                    call(w(W, "D2Ev").c_str(), {wcopy});
                    call(w(W, "D2Ev").c_str(), {wfull});
                    call(w(W, "5clearEv").c_str(), {wother});
                }
                // The narrow members of the same list.
                const uint32_t nobj = warg + 0x200;
                memory.write<uint32_t>(nobj, 0);
                call("__ZNSsC1EPKcRKSaIcE", {nobj, put(warg + 0x300, "narrow"), 0});
                const uint32_t nd = memory.read<uint32_t>(nobj);
                call("__ZNSs5eraseEN9__gnu_cxx17__normal_iteratorIPcSsEE", {nobj, nd});
                call("__ZNSs6insertEN9__gnu_cxx17__normal_iteratorIPcSsEEc", {nobj, memory.read<uint32_t>(nobj), 'N'});
                const uint32_t nd2 = memory.read<uint32_t>(nobj);
                printf("  string erase(begin), insert(begin, N) = \"%.*s\"\n", (int)memory.read<uint32_t>(nd2 - 12),
                       (const char*)memory.host(nd2));
                num("...insert left it leaked", (int32_t)memory.read<uint32_t>(nd2 - 4) == -1);
                call("__ZNSsaSEc", {nobj, 'z'});
                num("string = z is one character", memory.read<uint32_t>(memory.read<uint32_t>(nobj) - 12));
                num("string max_size", call("__ZNKSs8max_sizeEv", {nobj}));
                // Strings filled a character at a time, and how often each was
                // moved: libstdc++ gives a growth twice the room there was
                // and fills it out to the end of its page (_S_create), so
                // 70000 characters are sixteen moves. The first is filled as
                // a guest's own code fills one -- push_back is inlined in it
                // and asks for reserve(size + 1) at each character -- and the
                // others by the calls.
                {
                    constexpr uint32_t kFilled = 70000;
                    const uint32_t s1 = warg + 0x210;
                    auto timed = [&](const std::string& what, const std::function<void(uint32_t)>& add) {
                        memory.write<uint32_t>(s1, 0);
                        call("__ZNSsC1EPKcRKSaIcE", {s1, put(warg + 0x300, "r"), 0});
                        uint32_t moves = 0, at = memory.read<uint32_t>(s1);
                        const auto began = std::chrono::steady_clock::now();
                        for (uint32_t i = 1; i < kFilled; ++i) {
                            add('a' + i % 26);
                            if (memory.read<uint32_t>(s1) != at) ++moves;
                            at = memory.read<uint32_t>(s1);
                        }
                        const double took = std::chrono::duration<double>(
                            std::chrono::steady_clock::now() - began).count();
                        num((what + ": characters").c_str(), memory.read<uint32_t>(at - 12));
                        num((what + ": room").c_str(), memory.read<uint32_t>(at - 8));
                        num((what + ": moves").c_str(), moves);
                        bool right = memory.read<uint8_t>(at) == 'r' && !memory.read<uint8_t>(at + kFilled);
                        for (uint32_t i = 1; right && i < kFilled; ++i)
                            right = memory.read<uint8_t>(at + i) == 'a' + i % 26;
                        num((what + ": as added").c_str(), right);
                        num((what + ": in five seconds").c_str(), took < 5.0);
                    };
                    timed("inlined", [&](uint32_t c) {
                        uint32_t d = memory.read<uint32_t>(s1);
                        const uint32_t len = memory.read<uint32_t>(d - 12);
                        if (len + 1 > memory.read<uint32_t>(d - 8) ||
                            static_cast<int32_t>(memory.read<uint32_t>(d - 4)) > 0) {
                            call("__ZNSs7reserveEm", {s1, len + 1});
                            d = memory.read<uint32_t>(s1);
                        }
                        memory.write<uint8_t>(d + len, static_cast<uint8_t>(c));
                        memory.write<uint8_t>(d + len + 1, 0);
                        memory.write<uint32_t>(d - 12, len + 1);
                    });
                    timed("push_back", [&](uint32_t c) { call("__ZNSs9push_backEc", {s1, c}); });
                    timed("+= char", [&](uint32_t c) { call("__ZNSspLEc", {s1, c}); });
                    timed("append", [&](uint32_t c) {
                        memory.write<uint8_t>(warg + 0x300, static_cast<uint8_t>(c));
                        call("__ZNSs6appendEPKcm", {s1, warg + 0x300, 1});
                    });
                    // A string added to itself, which moves as it is read.
                    call("__ZNSsC1EPKcRKSaIcE", {s1, put(warg + 0x300, "twice"), 0});
                    call("__ZNSspLERKSs", {s1, s1});
                    gnu("a string added to itself", s1);
                    // reserve() gives up room that is not wanted, down to the
                    // characters there are, as the library's did.
                    call("__ZNSs7reserveEm", {s1, 100});
                    num("reserve(100) of ten", memory.read<uint32_t>(memory.read<uint32_t>(s1) - 8));
                    call("__ZNSs7reserveEm", {s1, 0});
                    num("...and then reserve(0)", memory.read<uint32_t>(memory.read<uint32_t>(s1) - 8));
                    gnu("...the characters kept", s1);
                    num("_S_create(5000, 0)",
                        memory.read<uint32_t>(call("__ZNSs4_Rep9_S_createEmmRKSaIcE", {5000, 0, 0}) + 4));
                    num("_S_create(3000, 2000)",
                        memory.read<uint32_t>(call("__ZNSs4_Rep9_S_createEmmRKSaIcE", {3000, 2000, 0}) + 4));
                }
            }

            // The standard exception classes. What is under test is the three
            // things a throw needs: a vptr the guest can dispatch what()
            // through, a type_info graph a catch can walk, and a message that
            // survives being copied.
            hdr("C++ exception classes");
            const uint32_t rt_vtable = bridge.cxxRuntimeSymbol("__ZTVSt13runtime_error");
            const uint32_t rt_type = bridge.cxxRuntimeSymbol("__ZTISt13runtime_error");
            call("__ZNSt13runtime_errorC1EPKc", {exc, put(arg, "boom")});
            num("runtime_error vptr",
                memory.read<uint32_t>(exc) == rt_vtable + 8 ? 1 : 0);
            num("vtable names its type_info",
                memory.read<uint32_t>(rt_vtable + 4) == rt_type ? 1 : 0);
            num("its base is std::exception",
                memory.read<uint32_t>(rt_type + 8) ==
                        bridge.cxxRuntimeSymbol("__ZTISt9exception")
                    ? 1
                    : 0);
            // Every slot the guest dispatches through has to be branchable,
            // and a trap is the only address in the guest's world that means
            // "ask this side".
            num("the destructor slot is a trap",
                Loader::isTrap(memory.read<uint32_t>(rt_vtable + 8)) ? 1 : 0);
            num("the what slot is a trap",
                Loader::isTrap(memory.read<uint32_t>(rt_vtable + 16)) ? 1 : 0);
            text("runtime_error what", call("__ZNKSt13runtime_error4whatEv", {exc}));
            // Copying shares the characters and counts the new owner, which is
            // what both libraries do; the destructor gives the count back.
            call("__ZNSt13runtime_errorC1ERKS_", {exc2, exc});
            num("a copy shares the message",
                memory.read<uint32_t>(exc2 + 4) == memory.read<uint32_t>(exc + 4) ? 1 : 0);
            num("and counts the new owner", gnurefs(exc + 4));
            call("__ZNSt13runtime_errorD1Ev", {exc2});
            num("the copy gave its count back", gnurefs(exc + 4));
            text("what after the copy went", call("__ZNKSt13runtime_error4whatEv", {exc}));
            call("__ZNSt13runtime_errorD1Ev", {exc});
            call("__ZNSt9bad_allocC1Ev", {exc});
            text("bad_alloc what", call("__ZNKSt9bad_alloc4whatEv", {exc}));
            text("exception what", call("__ZNKSt9exception4whatEv", {exc}));
            return 0;
        }
