// Part of core/host/m32run.cpp: main's probe --imageslack.
        if (do_imageslack) {
            hdr("what is above the image");
            // On a device the megabytes above an image held dyld's data and
            // the first malloc regions, so a guest's load a little past its
            // image's end read something and went on. The loader maps a span
            // of zeroes there. This asks where the image ends, what a load a
            // quarter of the span past that finds -- many pages past the
            // image's last, as a guest that indexes a table with a number it
            // has not checked yet reads -- and that the span is clear of
            // everything else the session maps. IOS32_IMAGE_SLACK=0 maps
            // nothing.
            uint32_t top = 0;
            {
                const ImageSegment* segs = img.segments();
                for (uint32_t i = 0; i < img.segmentCount(); ++i)
                    top = std::max(top, segs[i].vmaddr + segs[i].vmsize);
            }
            const auto [from, to] = loader.imageSlack();
            const uint32_t page = static_cast<uint32_t>(memory.pageSize());
            const uint32_t past = kImageSlackSize / 4;
            const uint32_t at = top + past;
            printf("  %-40s %s\n", "a span is mapped above the image",
                   to > from ? "yes" : "no");
            printf("  %-40s %s\n", "...from the page boundary at its end",
                   to > from && from >= top && from - top < page && from % page == 0
                       ? "yes" : "no");
            printf("  %-40s %#x\n", "...of", to - from);
            printf("  %-40s %s\n", "...below the libraries",
                   to > from && to <= kLibraryBase ? "yes" : "no");
            // The byte itself, as guest memory answers a load of it.
            {
                const bool mapped = memory.isMapped(at) && memory.regionEnd(at) > at;
                char asked[48];
                snprintf(asked, sizeof asked, "the image's end + %#x is mapped", past);
                printf("  %-40s %s\n", asked, mapped ? "yes" : "no");
                printf("  %-40s %s\n", "...reads as",
                       mapped ? std::to_string(memory.read<uint8_t>(at)).c_str() : "(a fault)");
                printf("  %-40s %s\n", "...and can be written",
                       mapped && memory.isWritable(at) ? "yes" : "no");
                // Through libc, as a guest's own memchr would touch it: the
                // bridge checks a span before it reads one.
                Interpreter probe(img, memory, loader);
                for (uint32_t& r : probe.cpu().r) r = 0;
                probe.cpu().r[0] = at;
                probe.cpu().r[1] = 0x7f;
                probe.cpu().r[2] = 16;
                probe.cpu().lr() = 0;
                std::string serr;
                const bool ok = bridge.libc().call("_memchr", probe, bridge, &serr);
                printf("  %-40s %s\n", "...memchr over sixteen bytes of it",
                       !ok ? ("refused: " + serr).c_str()
                           : probe.cpu().r[0] == 0 ? "finds nothing" : "found something");
            }
            // The image's own last page is as it was: not made writable by
            // the span beside it.
            printf("  %-40s %s\n", "the image's last byte is read-only",
                   top && memory.isMapped(top - 1) && !memory.isWritable(top - 1) ? "yes" : "no");
        }
