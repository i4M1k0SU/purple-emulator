// Part of core/host/m32run.cpp: main's probes --oldglyphs and --oldglyphs-one.
        if (do_oldglyphs_one) {
            hdr("the old shows of glyphs, as a guest calls them");
            // One way of answering them, which is the process's: the OS's own
            // functions, or with IOS32_OLD_GLYPHS=ours the CoreText drawing.
            // --oldglyphs runs this twice and sets the two side by side.
            //
            // The calls are made as a guest makes them, words in registers
            // and on the stack and floats in guest memory, through the
            // bridge's dispatch: _CGContextSetFont, _CGContextSetFontSize and
            // the three shows (CgBridge::oldGlyphs), and
            // _CGContextSetCharacterSpacing and _CGContextSelectFont (the
            // generated pass-through). The text matrix and the graphics
            // state are set on the context directly: their arms are in the
            // half of the bridge built for the phone and only forward.
            //
            // The context is flipped as UIKit's is and the text matrix turns
            // the text the right way up again, as a guest drawing a label
            // into such a context sets it.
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
            bool declined = false;
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                const uint32_t sp = scratch + 0x7000;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) {
                    printf("oldglyphs: declined %s\n", sym);
                    declined = true;
                }
            };
            auto word = [](float v) {
                uint32_t bits;
                memcpy(&bits, &v, 4);
                return bits;
            };
            const int W = 400, H = 200;
            auto make = [&]() {
                CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
                CGContextRef c = CGBitmapContextCreate(nullptr, W, H, 8, W * 4, rgb,
                                                       kCGImageAlphaPremultipliedLast);
                CGColorSpaceRelease(rgb);
                CGContextTranslateCTM(c, 0, H);
                CGContextScaleCTM(c, 1, -1);
                CGContextSetRGBFillColor(c, 1, 1, 1, 1);
                CGContextSetTextMatrix(c, CGAffineTransformMake(1, 0, 0, -1, 0, 0));
                return c;
            };
            // What a case left: how many pixels have ink, the rows and
            // columns that bound them, and the text position.
            auto say = [&](const char* name, CGContextRef c) {
                int n = 0, r0 = -1, r1 = -1, c0 = -1, c1 = -1;
                const auto* p = static_cast<const uint8_t*>(CGBitmapContextGetData(c));
                const size_t bpr = CGBitmapContextGetBytesPerRow(c);
                for (int y = 0; y < H; ++y)
                    for (int x = 0; x < W; ++x) {
                        if (p[y * bpr + x * 4 + 3] <= 32) continue;
                        ++n;
                        if (r0 < 0) r0 = y;
                        r1 = y;
                        if (c0 < 0 || x < c0) c0 = x;
                        if (x > c1) c1 = x;
                    }
                const CGPoint at = CGContextGetTextPosition(c);
                printf("oldglyphs: %s %d %d %d %d %d %.2f %.2f\n", name, n, r0, r1, c0, c1, at.x,
                       at.y);
                CGContextRelease(c);
            };

            CGFontRef font = CGFontCreateWithFontName(CFSTR("Helvetica"));
            CGFontRef other = CGFontCreateWithFontName(CFSTR("Times-Roman"));
            const int em = font ? CGFontGetUnitsPerEm(font) : 0;
            if (!font || !other || em <= 0) {
                printf("oldglyphs: nofont\n");
                return 0;
            }
            const uint32_t font_w = bridge.handleFor((void*)font);
            const uint32_t other_w = bridge.handleFor((void*)other);
            const size_t n = 5;
            CGGlyph glyphs[n] = {};
            {
                CTFontRef ct = CTFontCreateWithGraphicsFont(font, 24, nullptr, nullptr);
                const UniChar chars[n] = {'H', 'e', 'l', 'l', 'o'};
                CTFontGetGlyphsForCharacters(ct, chars, glyphs, n);
                CFRelease(ct);
            }
            int units[n] = {};
            CGFontGetGlyphAdvances(font, glyphs, n, units);
            // In guest memory: the glyphs, positions that climb as they go
            // and advances wider than the font's own -- so that neither can
            // be mistaken for the other -- as pairs of floats, and a name.
            const uint32_t glyphs_at = scratch + 0x1000, positions_at = scratch + 0x1100,
                           advances_at = scratch + 0x1200, name_at = scratch + 0x1300;
            memcpy(memory.host(glyphs_at), glyphs, sizeof glyphs);
            {
                float pen = 0;
                for (uint32_t i = 0; i < n; ++i) {
                    const float adv = units[i] * 24.0f / em;
                    memory.write<float>(positions_at + 8 * i, pen);
                    memory.write<float>(positions_at + 8 * i + 4, 3.0f * i);
                    memory.write<float>(advances_at + 8 * i, adv + 2);
                    memory.write<float>(advances_at + 8 * i + 4, 1);
                    pen += adv;
                }
            }
            memcpy(memory.host(name_at), "Helvetica", 10);
            auto set = [&](CGContextRef c, uint32_t f, float size) {
                const uint32_t cw = bridge.handleFor((void*)c);
                call("_CGContextSetFont", {cw, f});
                call("_CGContextSetFontSize", {cw, word(size)});
                return cw;
            };
            auto at_point = [&](uint32_t cw) {
                call("_CGContextShowGlyphsAtPoint",
                     {cw, word(150), word(100), glyphs_at, static_cast<uint32_t>(n)});
            };
            {
                CGContextRef c = make();
                at_point(set(c, font_w, 24));
                say("AtPoint", c);
            }
            {
                CGContextRef c = make();
                const uint32_t cw = set(c, font_w, 24);
                CGContextSetTextPosition(c, 150, 100);
                call("_CGContextShowGlyphsAtPositions",
                     {cw, glyphs_at, positions_at, static_cast<uint32_t>(n)});
                say("AtPositions", c);
            }
            {
                CGContextRef c = make();
                const uint32_t cw = set(c, font_w, 24);
                CGContextSetTextPosition(c, 150, 100);
                call("_CGContextShowGlyphsWithAdvances",
                     {cw, glyphs_at, advances_at, static_cast<uint32_t>(n)});
                say("WithAdvances", c);
            }
            // The three things the CoreText drawing does not do. Six points
            // between the characters, added by AtPoint...
            {
                CGContextRef c = make();
                const uint32_t cw = set(c, font_w, 24);
                call("_CGContextSetCharacterSpacing", {cw, word(6)});
                at_point(cw);
                say("spaced", c);
            }
            // ...a font and a size that come back with the graphics state:
            // another face at twice the size is set inside a save and a
            // restore, and the show after it is the first font's...
            {
                CGContextRef c = make();
                const uint32_t cw = set(c, font_w, 24);
                CGContextSaveGState(c);
                set(c, other_w, 48);
                CGContextRestoreGState(c);
                at_point(cw);
                say("restored", c);
            }
            // ...and a font chosen by name, with no CGContextSetFont at all.
            {
                CGContextRef c = make();
                const uint32_t cw = bridge.handleFor((void*)c);
                call("_CGContextSelectFont", {cw, name_at, word(24), 1 /* MacRoman */});
                at_point(cw);
                say("selected", c);
            }
            printf("oldglyphs: %s\n", declined ? "incomplete" : "end");
            return 0;
        }
        if (do_oldglyphs) {
            hdr("the old shows of glyphs, by the OS and by the CoreText drawing");
            // CGContextShowGlyphsAtPoint, ...AtPositions and ...WithAdvances
            // go to the OS's own functions, and IOS32_OLD_GLYPHS=ours draws
            // them here with CoreText instead. Which is read once a process,
            // so --oldglyphs-one is run twice, once each way, and what the
            // two said is set side by side: whether each draws, whether the
            // ink is in the same place to within two pixels, whether the
            // text position was left in the same place; and the three things
            // the OS does and the CoreText drawing does not.
            struct Left {
                int ink = -1, r0 = -1, r1 = -1, c0 = -1, c1 = -1;
                double x = 0, y = 0;
            };
            auto run = [&](bool ours, bool* whole) {
                std::map<std::string, Left> got;
                if (ours) setenv("IOS32_OLD_GLYPHS", "ours", 1);
                else unsetenv("IOS32_OLD_GLYPHS");
                const std::string cmd = std::string("'") + argv[0] + "' '" + argv[1] +
                                        "' --oldglyphs-one --classes 0 2>/dev/null";
                *whole = false;
                FILE* p = popen(cmd.c_str(), "r");
                if (!p) return got;
                char line[512];
                while (fgets(line, sizeof line, p)) {
                    char name[32];
                    Left l;
                    if (sscanf(line, "oldglyphs: %31s %d %d %d %d %d %lf %lf", name, &l.ink, &l.r0,
                               &l.r1, &l.c0, &l.c1, &l.x, &l.y) == 8)
                        got[name] = l;
                    else if (!strncmp(line, "oldglyphs: end", 14)) *whole = true;
                }
                pclose(p);
                return got;
            };
            bool os_whole = false, ours_whole = false;
            auto os = run(false, &os_whole);
            auto ours = run(true, &ours_whole);
            auto num = [&](const std::string& what, bool v) {
                printf("  %-66s %d\n", what.c_str(), v ? 1 : 0);
            };
            auto near = [](const Left& a, const Left& b) {
                return a.ink > 0 && b.ink > 0 && abs(a.r0 - b.r0) <= 2 && abs(a.r1 - b.r1) <= 2 &&
                       abs(a.c0 - b.c0) <= 2 && abs(a.c1 - b.c1) <= 2;
            };
            auto note = [&](const char* name) {
                const Left& a = os[name];
                const Left& b = ours[name];
                printf("note: %s: the OS %d pixels, rows %d..%d cols %d..%d, at %.2f,%.2f; "
                       "CoreText %d pixels, rows %d..%d cols %d..%d, at %.2f,%.2f\n",
                       name, a.ink, a.r0, a.r1, a.c0, a.c1, a.x, a.y, b.ink, b.r0, b.r1, b.c0,
                       b.c1, b.x, b.y);
            };
            num("both ways ran to the end (1)", os_whole && ours_whole);
            for (const char* name : {"AtPoint", "AtPositions", "WithAdvances"}) {
                const Left& a = os[name];
                const Left& b = ours[name];
                const std::string tag = name;
                num(tag + ": the OS draws (1)", a.ink > 0);
                num(tag + ": the CoreText drawing draws (1)", b.ink > 0);
                num(tag + ": the ink is in the same place (1)", near(a, b));
                num(tag + ": the position too (1)",
                    a.ink >= 0 && b.ink >= 0 && fabs(a.x - b.x) < 0.01 && fabs(a.y - b.y) < 0.01);
                note(name);
            }
            // Five glyphs and six points after each: the last column of ink
            // is four of them further on, the text position five.
            {
                const Left &p = os["AtPoint"], &s = os["spaced"];
                const Left &q = ours["AtPoint"], &t = ours["spaced"];
                num("spacing: the OS's ink is 24 wider (1)",
                    s.ink > 0 && abs((s.c1 - s.c0) - (p.c1 - p.c0) - 24) <= 2);
                num("spacing: the OS's position is 30 further on (1)", fabs(s.x - p.x - 30) < 0.01);
                num("spacing: the CoreText drawing is as without (1)",
                    near(q, t) && fabs(q.x - t.x) < 0.01);
                note("spaced");
            }
            {
                const Left &p = os["AtPoint"], &s = os["restored"];
                const Left &q = ours["AtPoint"], &t = ours["restored"];
                num("a restored font: the OS draws with it (1)", near(p, s));
                num("a restored font: the CoreText drawing with the last set (1)",
                    t.ink > 0 && !near(q, t));
                note("restored");
            }
            {
                num("a font selected by name: the OS draws as with one set (1)",
                    near(os["AtPoint"], os["selected"]));
                num("a font selected by name: the CoreText drawing draws nothing (1)",
                    ours["selected"].ink == 0);
                note("selected");
            }
            return 0;
        }
