// Part of core/host/m32run.cpp: main's probe --retiredfont.
        if (do_retiredfont) {
            hdr("a font file the system no longer has, opened by its path");
            // An app of the iPhone OS 2 and 3 years that draws its own text
            // opens the system's Japanese face as a file, twice: a data
            // provider over the path and CGFontCreateWithDataProvider for the
            // metrics and the drawing, and its own FreeType, through fopen,
            // for which glyph a character is. The file is gone from today's
            // systems. The face is not, so the path is answered with a file
            // that has it first -- see guestSystemPath.
            //
            // Asked here as a guest asks: fopen, fread and stat through the
            // bridge, and the URL as _CGDataProviderCreateWithURL moves it
            // (that arm is in the half of the bridge built for the phone;
            // guestSystemFileURL is the whole of what it adds). What the two
            // readers then see is asked of the host: Core Graphics for the
            // font it makes of the file, Core Text for the file's first face,
            // which is the one a reader given a path and face 0 takes.
            //
            // IOS32_RETIRED_FONT_FILES=0 answers none of them.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0780000u, span = 0x8000u;
            {
                std::string perr;
                if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(scratch), 0, span);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                const uint32_t sp = scratch + 0x7000;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4,
                                             args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx =
                    loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("  %-46s declined\n", sym);
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto num = [&](const std::string& what, bool v) {
                printf("  %-46s %d\n", what.c_str(), v ? 1 : 0);
            };
            auto said = [&](const std::string& what, const std::string& v) {
                printf("  %-46s \"%s\"\n", what.c_str(), v.c_str());
            };
            auto cstr = [&](int slot, const std::string& s) {
                const uint32_t at = scratch + 0x1000 + static_cast<uint32_t>(slot) * 0x800;
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            auto text_of = [](CFStringRef s) {
                char buf[256] = {};
                if (s) CFStringGetCString(s, buf, sizeof buf, kCFStringEncodingUTF8);
                return std::string(buf);
            };
            // The first four bytes a guest's fopen and fread get of a path,
            // as text: "OTTO" or "ttcf", "true" for a TrueType file's
            // 00 01 00 00, and "-" where it does not open.
            auto opened_as = [&](const std::string& path) {
                const uint32_t fp = call("_fopen", {cstr(0, path), cstr(1, "rb")});
                if (!fp || fp == 0xDEADBEEFu) return std::string("-");
                const uint32_t buf = scratch + 0x3000;
                memset(memory.host(buf), 0, 8);
                const uint32_t got = call("_fread", {buf, 1, 4, fp});
                call("_fclose", {fp});
                const auto* b = static_cast<const uint8_t*>(memory.host(buf));
                if (got != 4) return std::string("short");
                if (memcmp(b, "\0\1\0\0", 4) == 0) return std::string("true");
                return std::string(reinterpret_cast<const char*>(b), 4);
            };
            struct Seen {
                std::string cg;     // the PostScript name of the font CG makes of it
                std::string first;  // ...and of the file's first face
                bool same_glyphs = false;
            };
            // What the two readers see of a guest's file URL.
            auto readers = [&](const std::string& guest_path) {
                Seen seen;
                CFURLRef asked = CFURLCreateFromFileSystemRepresentation(
                    nullptr, reinterpret_cast<const UInt8*>(guest_path.data()),
                    static_cast<CFIndex>(guest_path.size()), false);
                auto moved = static_cast<CFURLRef>(guestSystemFileURL(asked));
                CFURLRef url = moved ? moved : asked;
                CGDataProviderRef provider = CGDataProviderCreateWithURL(url);
                CGFontRef font = provider ? CGFontCreateWithDataProvider(provider) : nullptr;
                if (font) {
                    CFStringRef name = CGFontCopyPostScriptName(font);
                    seen.cg = text_of(name);
                    if (name) CFRelease(name);
                }
                CFArrayRef faces = font ? CTFontManagerCreateFontDescriptorsFromURL(url) : nullptr;
                if (faces && CFArrayGetCount(faces) > 0) {
                    auto first =
                        static_cast<CTFontDescriptorRef>(CFArrayGetValueAtIndex(faces, 0));
                    auto name = static_cast<CFStringRef>(
                        CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute));
                    seen.first = text_of(name);
                    if (name) CFRelease(name);
                    // A character map read from the first face, and the glyphs
                    // it names drawn with CG's font: katakana, hiragana, a
                    // kanji and a Latin letter have glyphs, and each is as
                    // wide in the one as in the other.
                    CTFontRef ct = CTFontCreateWithFontDescriptor(first, 36, nullptr);
                    const UniChar chars[4] = {0x30B9, 0x3042, 0x6F22, 'A'};
                    CGGlyph glyphs[4] = {0, 0, 0, 0};
                    const bool mapped = CTFontGetGlyphsForCharacters(ct, chars, glyphs, 4);
                    CGFontRef of_first = CTFontCopyGraphicsFont(ct, nullptr);
                    int here[4] = {0, 0, 0, 0}, there[4] = {-1, -1, -1, -1};
                    seen.same_glyphs =
                        mapped && of_first &&
                        CGFontGetNumberOfGlyphs(font) == CGFontGetNumberOfGlyphs(of_first) &&
                        CGFontGetGlyphAdvances(font, glyphs, 4, here) &&
                        CGFontGetGlyphAdvances(of_first, glyphs, 4, there) &&
                        memcmp(here, there, sizeof here) == 0 && here[0] > 0;
                    if (of_first) CGFontRelease(of_first);
                    CFRelease(ct);
                }
                if (faces) CFRelease(faces);
                if (font) CGFontRelease(font);
                if (provider) CGDataProviderRelease(provider);
                if (moved) CFRelease(moved);
                CFRelease(asked);
                return seen;
            };
            auto answer = [](const std::string& path) {
                std::string out;
                return guestSystemPath(path, &out) ? out : std::string();
            };

            const std::string w6 = "/System/Library/Fonts/Cache/HiraginoKakuGothicProNW6.otf",
                              w3 = "/System/Library/Fonts/Cache/HiraginoKakuGothicProNW3.otf";
            for (const std::string* path : {&w6, &w3}) {
                const std::string weight = path == &w6 ? "W6" : "W3";
                const std::string tag = opened_as(*path);
                num(weight + ": fopen opens a font (1)",
                    tag == "OTTO" || tag == "true" || tag == "ttcf");
                const uint32_t st = scratch + 0x4000;
                num(weight + ": stat finds it (1)", call("_stat", {cstr(0, *path), st}) == 0);
                const Seen seen = readers(*path);
                said(weight + ": the font CG makes of it", seen.cg);
                num(weight + ": ...is the file's first face (1)",
                    !seen.cg.empty() && seen.cg == seen.first);
                num(weight + ": ...glyph for glyph (1)", seen.same_glyphs);
            }
            num("the two weights are two files (1)",
                !answer(w6).empty() && answer(w6) != answer(w3));
            // A Latin face of the same years, further into a collection.
            {
                const std::string bold = "/System/Library/Fonts/Cache/HelveticaBold.ttf";
                const Seen seen = readers(bold);
                said("Helvetica Bold: the font CG makes of it", seen.cg);
                num("Helvetica Bold: ...its file's first face (1)",
                    !seen.cg.empty() && seen.cg == seen.first && opened_as(bold) != "-");
            }
            // The same file name in the fonts directory itself.
            num("in the directory itself: answered (1)",
                !answer("/System/Library/Fonts/HiraginoKakuGothicProNW6.otf").empty());
            // What is not answered: a name the table does not have, the name
            // outside the fonts directory, and a path that climbs out of it.
            num("a name of no such era: as it is (1)",
                answer("/System/Library/Fonts/Cache/NoSuchFace.otf").empty());
            num("...and it does not open (1)",
                opened_as("/System/Library/Fonts/Cache/NoSuchFace.otf") == "-");
            num("outside the fonts directory: as it is (1)",
                answer("/tmp/HiraginoKakuGothicProNW6.otf").empty() &&
                    answer("/System/Library/HiraginoKakuGothicProNW6.otf").empty());
            num("climbing out of it: as it is (1)",
                answer("/System/Library/Fonts/../HiraginoKakuGothicProNW6.otf").empty());
            // Not compared: where the answers are, for a person reading the run.
            printf("note: W6 is answered from %s\n", answer(w6).c_str());
            return 0;
        }
