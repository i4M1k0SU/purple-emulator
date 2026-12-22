// Part of core/host/m32run.cpp: main's probe --showglyphs.
        if (do_showglyphs) {
            hdr("glyphs shown the old way, beside the context's own");
            // CGContextShowGlyphsAtPoint, ...AtPositions and ...WithAdvances
            // go to the OS's own functions, and with IOS32_OLD_GLYPHS=ours
            // are drawn by the bridge with CoreText instead
            // (CgBridge::showGlyphsAtPoint and the two beside it; --oldglyphs
            // makes a guest's calls of them). This is that drawing beside
            // CoreGraphics' own: each of the three is drawn both ways into
            // two bitmaps set up alike, under four text matrices, and two
            // things are compared: where the ink is, as the rows and columns
            // that bound it, and where the text position was left.
            //
            // The contexts are flipped as UIKit's are. The second matrix is
            // the one a guest sets in such a context to turn its text the
            // right way up again.
            const int W = 400, H = 200;
            struct Box {
                int r0 = -1, r1 = -1, c0 = -1, c1 = -1;
            };
            auto make = [&](CGFontRef font) {
                CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
                CGContextRef c = CGBitmapContextCreate(nullptr, W, H, 8, W * 4, rgb,
                                                       kCGImageAlphaPremultipliedLast);
                CGColorSpaceRelease(rgb);
                CGContextTranslateCTM(c, 0, H);
                CGContextScaleCTM(c, 1, -1);
                CGContextSetRGBFillColor(c, 1, 1, 1, 1);
                CGContextSetFont(c, font);
                CGContextSetFontSize(c, 24);
                return c;
            };
            auto ink = [&](CGContextRef c) {
                Box b;
                const auto* p = static_cast<const uint8_t*>(CGBitmapContextGetData(c));
                const size_t bpr = CGBitmapContextGetBytesPerRow(c);
                for (int y = 0; y < H; ++y)
                    for (int x = 0; x < W; ++x) {
                        if (p[y * bpr + x * 4 + 3] <= 32) continue;
                        if (b.r0 < 0) b.r0 = y;
                        b.r1 = y;
                        if (b.c0 < 0 || x < b.c0) b.c0 = x;
                        if (x > b.c1) b.c1 = x;
                    }
                return b;
            };
            auto near = [](const Box& a, const Box& b) {
                return a.r0 >= 0 && abs(a.r0 - b.r0) <= 1 && abs(a.r1 - b.r1) <= 1 &&
                       abs(a.c0 - b.c0) <= 1 && abs(a.c1 - b.c1) <= 1;
            };
            auto num = [&](const std::string& what, bool v) {
                printf("  %-52s %d\n", what.c_str(), v ? 1 : 0);
            };

            CGFontRef font = CGFontCreateWithFontName(CFSTR("Helvetica"));
            const int em = font ? CGFontGetUnitsPerEm(font) : 0;
            num("the font is there (1)", font && em > 0);
            if (!font || em <= 0) return 0;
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
            // Positions that climb as they go and advances wider than the
            // font's own, so that neither can be mistaken for the other.
            CGPoint positions[n];
            CGSize advances[n];
            double positions2[2 * n], advances2[2 * n];
            {
                CGFloat pen = 0;
                for (size_t i = 0; i < n; ++i) {
                    const CGFloat adv = units[i] * 24.0 / em;
                    positions[i] = CGPointMake(pen, 3.0 * i);
                    advances[i] = CGSizeMake(adv + 2, 1);
                    positions2[2 * i] = positions[i].x;
                    positions2[2 * i + 1] = positions[i].y;
                    advances2[2 * i] = advances[i].width;
                    advances2[2 * i + 1] = advances[i].height;
                    pen += adv;
                }
            }
            struct Matrix {
                const char* name;
                CGAffineTransform m;
            };
            const Matrix matrices[] = {
                {"identity", CGAffineTransformIdentity},
                {"flipped", CGAffineTransformMake(1, 0, 0, -1, 0, 0)},
                {"scaled", CGAffineTransformMake(1.5, 0, 0, 2, 0, 0)},
                {"turned", CGAffineTransformMake(0.866, 0.5, -0.5, 0.866, 0, 0)},
            };
            const char* const calls[] = {"AtPoint", "AtPositions", "WithAdvances"};
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            for (const Matrix& matrix : matrices) {
                for (int which = 0; which < 3; ++which) {
                    CGContextRef own = make(font), ours = make(font);
                    for (CGContextRef c : {own, ours}) {
                        CGContextSetTextMatrix(c, matrix.m);
                        // AtPoint is given its point; the other two start
                        // from the position the context has.
                        if (which != 0) CGContextSetTextPosition(c, 150, 100);
                    }
                    if (which == 0) {
                        CGContextShowGlyphsAtPoint(own, 150, 100, glyphs, n);
                        CgBridge::showGlyphsAtPoint(ours, font, 24, 150, 100, glyphs, n);
                    } else if (which == 1) {
                        CGContextShowGlyphsAtPositions(own, glyphs, positions, n);
                        CgBridge::showGlyphsAtPositions(ours, font, 24, glyphs, positions2, n);
                    } else {
                        CGContextShowGlyphsWithAdvances(own, glyphs, advances, n);
                        CgBridge::showGlyphsWithAdvances(ours, font, 24, glyphs, advances2, n);
                    }
                    const Box a = ink(own), b = ink(ours);
                    const CGPoint at = CGContextGetTextPosition(own),
                                  bt = CGContextGetTextPosition(ours);
                    const std::string tag = std::string(matrix.name) + " " + calls[which];
                    num(tag + ": the context's own draws (1)", a.r0 >= 0);
                    num(tag + ": the ink is where its is (1)", near(a, b));
                    num(tag + ": the position too (1)",
                        fabs(at.x - bt.x) < 0.01 && fabs(at.y - bt.y) < 0.01);
                    // Not compared: the numbers, for a person reading the run.
                    printf("note: %s: rows %d..%d cols %d..%d at %.2f,%.2f; "
                           "ours rows %d..%d cols %d..%d at %.2f,%.2f\n",
                           tag.c_str(), a.r0, a.r1, a.c0, a.c1, at.x, at.y, b.r0, b.r1, b.c0,
                           b.c1, bt.x, bt.y);
                    CGContextRelease(own);
                    CGContextRelease(ours);
                }
            }
#pragma clang diagnostic pop
            CGFontRelease(font);
            return 0;
        }
