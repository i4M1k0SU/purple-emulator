// Part of core/src/bridge/cg_bridge.mm: CgBridge::call()'s chain: paths, gradients, data providers, fonts and images.
    // How long the component array is depends on the colour space the context
    // is currently set to, which there is no way to ask it for -- and no need
    // to: the context is the guest's own, so it reads back exactly as many
    // components as the guest meant to write, and widening a few words past
    // them costs nothing because a space never names more than it has. What
    // does matter is not walking off the end of the array to do it, so the
    // reach stops at the end of the region the pointer starts in.
    if (sym == "_CGContextSetFillColor" || sym == "_CGContextSetStrokeColor") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        uint32_t comps = a.u();
        CGFloat v[8] = {};
        uint32_t end = comps ? memory.regionEnd(comps) : 0;
        uint32_t n = end > comps ? (end - comps) / 4 : 0;
        if (n > 8) n = 8;
        for (uint32_t i = 0; i < n; ++i) v[i] = memory.read<float>(comps + i * 4);
        if (c && n) {
            if (sym == "_CGContextSetFillColor") CGContextSetFillColor(c, v);
            else CGContextSetStrokeColor(c, v);
        }
        return true;
    }

    // ------------------------------------------------------------- CGPath
    //
    // A path built as an object rather than in a context. Every one of these
    // takes an optional `const CGAffineTransform *` second, and that pointer
    // is the guest's: six floats where the host wants six doubles, so it is
    // read and widened rather than cast. Null is the common case and means the
    // identity, which is why the widened copy only exists when there is one.
    auto xform_ptr = [&](uint32_t p, CGAffineTransform* out) -> bool {
        if (!p || memory.regionEnd(p) < static_cast<uint64_t>(p) + 24) return false;
        out->a = memory.read<float>(p);
        out->b = memory.read<float>(p + 4);
        out->c = memory.read<float>(p + 8);
        out->d = memory.read<float>(p + 12);
        out->tx = memory.read<float>(p + 16);
        out->ty = memory.read<float>(p + 20);
        return true;
    };
    if (sym == "_CGPathCreateMutable") {
        ++calls_;
        give(CGPathCreateMutable());
        return true;
    }
    if (sym == "_CGPathRelease" || sym == "_CGPathRetain") {
        ++calls_;
        uint32_t h = a.u();
        if (auto p = static_cast<CGPathRef>(obj(h))) {
            if (sym == "_CGPathRetain") CGPathRetain(p);
            else CGPathRelease(p);
        }
        ret(sym == "_CGPathRetain" ? h : 0);
        return true;
    }
    if (sym == "_CGPathCloseSubpath") {
        ++calls_;
        if (auto p = static_cast<CGMutablePathRef>(obj(a.u()))) CGPathCloseSubpath(p);
        return true;
    }
    if (sym == "_CGPathMoveToPoint" || sym == "_CGPathAddLineToPoint") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGFloat x = a.cgf(), y = a.cgf();
        if (p) {
            if (sym == "_CGPathMoveToPoint") CGPathMoveToPoint(p, has_t ? &t : nullptr, x, y);
            else CGPathAddLineToPoint(p, has_t ? &t : nullptr, x, y);
        }
        return true;
    }
    // A cubic segment, which is how the guest's own jump animation is drawn --
    // -[UIView SetJumpEffectBaseX:BaseY:] builds its arc out of four of these.
    if (sym == "_CGPathAddCurveToPoint") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGFloat c1x = a.cgf(), c1y = a.cgf(), c2x = a.cgf(), c2y = a.cgf();
        CGFloat x = a.cgf(), y = a.cgf();
        if (p) CGPathAddCurveToPoint(p, has_t ? &t : nullptr, c1x, c1y, c2x, c2y, x, y);
        return true;
    }
    if (sym == "_CGPathAddArcToPoint") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGFloat x1 = a.cgf(), y1 = a.cgf(), x2 = a.cgf(), y2 = a.cgf(), r = a.cgf();
        if (p) CGPathAddArcToPoint(p, has_t ? &t : nullptr, x1, y1, x2, y2, r);
        return true;
    }
    // The other arc: a centre and two angles rather than a corner to round
    // off. What calls it is an app's own button class, drawing its own rounded
    // corners on whatever screen it is put on.
    if (sym == "_CGPathAddArc") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGFloat x = a.cgf(), y = a.cgf(), radius = a.cgf();
        CGFloat start = a.cgf(), end = a.cgf();
        // The low byte, not the word. CGContextAddArc further up this file
        // takes an `int` here and so reads the whole one; this one is declared
        // `bool`, and an argument narrower than a word says nothing about the
        // bits above it -- the caller only has to have written the byte.
        bool clockwise = (a.u() & 0xffu) != 0;
        if (p) CGPathAddArc(p, has_t ? &t : nullptr, x, y, radius, start, end, clockwise);
        return true;
    }
    if (sym == "_CGPathAddRect") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGRect r = rect();
        if (p) CGPathAddRect(p, has_t ? &t : nullptr, r);
        return true;
    }
    // ---- the rest of CGPath, each with the guest's transform pointer and
    //      its four-byte CGFloats
    auto rectsAt = [&](uint32_t at, uint32_t n, std::vector<CGRect>* out) {
        out->clear();
        if (n > (1u << 16) || (n && memory.regionEnd(at) < uint64_t(at) + n * 16ull)) return false;
        for (uint32_t i = 0; i < n; ++i)
            out->push_back(CGRectMake(memory.read<float>(at + i * 16), memory.read<float>(at + i * 16 + 4),
                                      memory.read<float>(at + i * 16 + 8),
                                      memory.read<float>(at + i * 16 + 12)));
        return true;
    };
    auto putRectAt = [&](uint32_t at, CGRect r) {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 16) return;
        const float f[4] = {(float)r.origin.x, (float)r.origin.y, (float)r.size.width,
                            (float)r.size.height};
        memory.writeBytes(at, f, 16);
    };
    if (sym == "_CGPathAddEllipseInRect" || sym == "_CGPathAddRoundedRect") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGRect r = rect();
        if (sym == "_CGPathAddEllipseInRect") {
            if (p) CGPathAddEllipseInRect(p, has_t ? &t : nullptr, r);
        } else {
            const CGFloat cw = a.cgf(), ch = a.cgf();
            // CoreGraphics asserts on a corner wider than half the side; GL's
            // apps of this era clamp it themselves only sometimes.
            if (p) CGPathAddRoundedRect(p, has_t ? &t : nullptr, r,
                                        std::min(cw, r.size.width / 2), std::min(ch, r.size.height / 2));
        }
        return true;
    }
    if (sym == "_CGPathAddQuadCurveToPoint") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGFloat cx = a.cgf(), cy = a.cgf(), x = a.cgf(), y = a.cgf();
        if (p) CGPathAddQuadCurveToPoint(p, has_t ? &t : nullptr, cx, cy, x, y);
        return true;
    }
    if (sym == "_CGPathAddRelativeArc") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        CGFloat x = a.cgf(), y = a.cgf(), radius = a.cgf(), start = a.cgf(), delta = a.cgf();
        if (p) CGPathAddRelativeArc(p, has_t ? &t : nullptr, x, y, radius, start, delta);
        return true;
    }
    if (sym == "_CGPathAddRects") {
        ++calls_;
        auto p = static_cast<CGMutablePathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        const uint32_t at = a.u(), n = a.u();
        std::vector<CGRect> rs;
        if (p && rectsAt(at, n, &rs)) CGPathAddRects(p, has_t ? &t : nullptr, rs.data(), rs.size());
        return true;
    }
    if (sym == "_CGPathContainsPoint") {
        ++calls_;
        auto p = static_cast<CGPathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        const CGFloat x = a.cgf(), y = a.cgf();
        const bool eo = a.u() != 0;
        ret(p && CGPathContainsPoint(p, has_t ? &t : nullptr, CGPointMake(x, y), eo) ? 1 : 0);
        return true;
    }
    if (sym == "_CGPathIsRect") {
        ++calls_;
        auto p = static_cast<CGPathRef>(obj(a.u()));
        const uint32_t out = a.u();
        CGRect r = CGRectZero;
        const bool is = p && CGPathIsRect(p, &r);
        if (is) putRectAt(out, r);
        ret(is ? 1 : 0);
        return true;
    }
    if (sym == "_CGPathCreateWithEllipseInRect") {
        ++calls_;
        CGRect r = rect();
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        give((void*)CGPathCreateWithEllipseInRect(r, has_t ? &t : nullptr));
        return true;
    }
    if (sym == "_CGPathCreateCopyByTransformingPath") {
        ++calls_;
        auto p = static_cast<CGPathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        give(p ? (void*)CGPathCreateCopyByTransformingPath(p, has_t ? &t : nullptr) : nullptr);
        return true;
    }
    if (sym == "_CGPathCreateCopyByStrokingPath") {
        ++calls_;
        auto p = static_cast<CGPathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        const CGFloat width = a.cgf();
        const CGLineCap cap = static_cast<CGLineCap>(a.u());
        const CGLineJoin join = static_cast<CGLineJoin>(a.u());
        const CGFloat miter = a.cgf();
        give(p ? (void*)CGPathCreateCopyByStrokingPath(p, has_t ? &t : nullptr, width, cap, join, miter)
               : nullptr);
        return true;
    }
    if (sym == "_CGPathCreateCopyByDashingPath") {
        ++calls_;
        auto p = static_cast<CGPathRef>(obj(a.u()));
        CGAffineTransform t;
        bool has_t = xform_ptr(a.u(), &t);
        const CGFloat phase = a.cgf();
        const uint32_t lengths = a.u(), n = a.u();
        std::vector<CGFloat> ls;
        if (n <= 1024 && (!n || memory.regionEnd(lengths) >= uint64_t(lengths) + n * 4ull))
            for (uint32_t i = 0; i < n; ++i) ls.push_back(memory.read<float>(lengths + i * 4));
        give(p ? (void*)CGPathCreateCopyByDashingPath(p, has_t ? &t : nullptr, phase,
                                                       ls.empty() ? nullptr : ls.data(), ls.size())
               : nullptr);
        return true;
    }
    // CGPathApply: every element through a guest function, each handed over
    // as the guest's CGPathElement -- its type and a pointer to its points as
    // pairs of four-byte floats -- in a scratch block of this side's.
    if (sym == "_CGPathApply") {
        ++calls_;
        auto p = static_cast<CGPathRef>(obj(a.u()));
        const uint32_t info = a.u(), fn = a.u();
        if (!p || !fn) return true;
        struct Walk {
            ObjCBridge* objc;
            GuestMemory* memory;
            uint32_t info, fn, scratch;
            bool failed;
        } walk{&objc, &memory, info, fn, objc.allocGuest(8 + 3 * 8), false};
        if (!walk.scratch) return true;
        CGPathApply(p, &walk, [](void* i, const CGPathElement* e) {
            auto* w = static_cast<Walk*>(i);
            if (w->failed) return;
            int n = 0;
            switch (e->type) {
                case kCGPathElementMoveToPoint: case kCGPathElementAddLineToPoint: n = 1; break;
                case kCGPathElementAddQuadCurveToPoint: n = 2; break;
                case kCGPathElementAddCurveToPoint: n = 3; break;
                default: n = 0; break;
            }
            const uint32_t pts = w->scratch + 8;
            for (int k = 0; k < n; ++k) {
                w->memory->write<float>(pts + k * 8, (float)e->points[k].x);
                w->memory->write<float>(pts + k * 8 + 4, (float)e->points[k].y);
            }
            w->memory->write<uint32_t>(w->scratch, (uint32_t)e->type);
            w->memory->write<uint32_t>(w->scratch + 4, pts);
            std::string why;
            if (!w->objc->callGuestPointer(w->fn, {w->info, w->scratch}, {}, nullptr, &why)) {
                NSLog(@"ios32: CGPathApply's function FAILED: %s", why.c_str());
                w->failed = true;
            }
        });
        return true;
    }
    if (sym == "_CGContextFillRects" || sym == "_CGContextClipToRects" || sym == "_CGContextAddRects") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        const uint32_t at = a.u(), n = a.u();
        std::vector<CGRect> rs;
        if (c && rectsAt(at, n, &rs) && !rs.empty()) {
            if (sym == "_CGContextFillRects") CGContextFillRects(c, rs.data(), rs.size());
            else if (sym == "_CGContextClipToRects") CGContextClipToRects(c, rs.data(), rs.size());
            else CGContextAddRects(c, rs.data(), rs.size());
        }
        return true;
    }
    // A point, a size or a rect out of the dictionary CGPointCreateDictionary-
    // Representation and its kin made, written at the guest's width.
    if (sym == "_CGPointMakeWithDictionaryRepresentation" ||
        sym == "_CGSizeMakeWithDictionaryRepresentation" ||
        sym == "_CGRectMakeWithDictionaryRepresentation") {
        ++calls_;
        auto d = static_cast<CFDictionaryRef>(obj(a.u()));
        const uint32_t out = a.u();
        bool ok = false;
        float f[4] = {0, 0, 0, 0};
        uint32_t n = 0;
        if (d && sym == "_CGPointMakeWithDictionaryRepresentation") {
            CGPoint v;
            if ((ok = CGPointMakeWithDictionaryRepresentation(d, &v))) { f[0] = v.x; f[1] = v.y; n = 2; }
        } else if (d && sym == "_CGSizeMakeWithDictionaryRepresentation") {
            CGSize v;
            if ((ok = CGSizeMakeWithDictionaryRepresentation(d, &v))) { f[0] = v.width; f[1] = v.height; n = 2; }
        } else if (d) {
            CGRect v;
            if ((ok = CGRectMakeWithDictionaryRepresentation(d, &v))) {
                f[0] = v.origin.x; f[1] = v.origin.y; f[2] = v.size.width; f[3] = v.size.height; n = 4;
            }
        }
        if (ok && out && memory.regionEnd(out) >= uint64_t(out) + n * 4) memory.writeBytes(out, f, n * 4);
        ret(ok ? 1 : 0);
        return true;
    }

    if (sym == "_CGContextAddPath") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        auto p = static_cast<CGPathRef>(obj(a.u()));
        if (c && p) CGContextAddPath(c, p);
        return true;
    }

    // --------------------------------------------------------- CGGradient
    //
    // Two guest float arrays, both sized by an explicit count, so the widening
    // is bounded by an argument rather than by a region. The component array
    // is `count * components-per-colour` long and the space says how many that
    // is; locations may be null, which means evenly spaced.
    if (sym == "_CGGradientCreateWithColorComponents") {
        ++calls_;
        auto space = static_cast<CGColorSpaceRef>(obj(a.u()));
        uint32_t comps = a.u(), locs = a.u();
        size_t count = a.u();
        void* made = nullptr;
        size_t per = space ? CGColorSpaceGetNumberOfComponents(space) + 1 : 0;
        uint64_t comp_bytes = static_cast<uint64_t>(count) * per * 4;
        if (space && comps && count &&
            memory.regionEnd(comps) >= static_cast<uint64_t>(comps) + comp_bytes) {
            std::vector<CGFloat> cv(count * per);
            for (size_t i = 0; i < cv.size(); ++i) {
                cv[i] = memory.read<float>(comps + static_cast<uint32_t>(i * 4));
            }
            std::vector<CGFloat> lv;
            if (locs && memory.regionEnd(locs) >= locs + count * 4ull) {
                lv.resize(count);
                for (size_t i = 0; i < count; ++i) {
                    lv[i] = memory.read<float>(locs + static_cast<uint32_t>(i * 4));
                }
            }
            made = (void*)CGGradientCreateWithColorComponents(
                space, cv.data(), lv.empty() ? nullptr : lv.data(), count);
        }
        give(made);
        return true;
    }
    // The colours are a CFArray the guest already holds as a handle, so only
    // the locations cross. Its length is the array's count, which is the one
    // place that number can be read from -- there is no count argument.
    //
    // And the colours in it as colours. An array made with null callbacks
    // holds the guest's words, which are handles; on a phone those words were
    // the colours themselves and CoreGraphics read them as such. A button of
    // the era fills itself with CFArrayCreateMutable(NULL, 2, NULL) and two
    // CFArrayAppendValue calls, and handed over as it is, CoreGraphics took a
    // handle for a CGColor and ended the launcher in CFGetTypeID. The
    // generated bridges do the same through objectsIfPlain; this one is
    // written by hand.
    if (sym == "_CGGradientCreateWithColors") {
        ++calls_;
        auto space = static_cast<CGColorSpaceRef>(obj(a.u()));
        auto colors = static_cast<CFArrayRef>(objc.plainArrayAsObjects(obj(a.u())));
        uint32_t locs = a.u();
        void* made = nullptr;
        if (colors) {
            size_t count = CFArrayGetCount(colors);
            std::vector<CGFloat> lv;
            if (locs && count &&
                memory.regionEnd(locs) >= locs + count * 4ull) {
                lv.resize(count);
                for (size_t i = 0; i < count; ++i) {
                    lv[i] = memory.read<float>(locs + static_cast<uint32_t>(i * 4));
                }
            }
            made = (void*)CGGradientCreateWithColors(space, colors,
                                                     lv.empty() ? nullptr : lv.data());
        }
        give(made);
        return true;
    }
    if (sym == "_CGGradientRelease" || sym == "_CGGradientRetain") {
        ++calls_;
        uint32_t h = a.u();
        if (auto g = static_cast<CGGradientRef>(obj(h))) {
            if (sym == "_CGGradientRetain") CGGradientRetain(g);
            else CGGradientRelease(g);
        }
        ret(sym == "_CGGradientRetain" ? h : 0);
        return true;
    }
    // A CGPoint is two guest words, in order, like every other geometry
    // argument here -- there is no padding between the two points.
    if (sym == "_CGContextDrawLinearGradient") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        auto g = static_cast<CGGradientRef>(obj(a.u()));
        CGPoint start = CGPointMake(a.cgf(), a.cgf());
        CGPoint end = CGPointMake(a.cgf(), a.cgf());
        CGGradientDrawingOptions opts = a.u();
        if (c && g) CGContextDrawLinearGradient(c, g, start, end, opts);
        return true;
    }
    if (sym == "_CGContextDrawRadialGradient") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        auto g = static_cast<CGGradientRef>(obj(a.u()));
        CGPoint start = CGPointMake(a.cgf(), a.cgf());
        CGFloat r0 = a.cgf();
        CGPoint end = CGPointMake(a.cgf(), a.cgf());
        CGFloat r1 = a.cgf();
        CGGradientDrawingOptions opts = a.u();
        if (c && g) CGContextDrawRadialGradient(c, g, start, r0, end, r1, opts);
        return true;
    }

    // ----------------------------------------------------- CGDataProvider
    //
    // The bytes are copied rather than pointed at, which is the one decision
    // in this group. A provider outlives the call by however long the image or
    // font built from it lives, and the guest's buffer does not have to: it
    // hands over a release callback precisely because it expects to be told
    // when to free. That callback is guest code, and it would be reached from
    // inside CoreGraphics on whatever thread dropped the last reference --
    // nowhere the interpreter can be entered from. So the copy is what makes
    // the lifetime the host's, and the cost is that the guest's own buffer is
    // released by nothing: one leak of a font or an image's worth of bytes,
    // against a use-after-free every time the guest frees first.
    //
    // And the copy is brought up to date from the guest's buffer where an
    // image is about to be made from it or drawn -- see makeGuestProvider.
    if (sym == "_CGDataProviderCreateWithData") {
        ++calls_;
        a.u();  // info, which only the release callback would have seen
        uint32_t data = a.u();
        uint32_t size = a.u();
        a.u();  // the release callback
        give((void*)makeGuestProvider(memory, data, size));
        return true;
    }
    if (sym == "_CGDataProviderCreateWithURL") {
        ++calls_;
        auto url = static_cast<CFURLRef>(obj(a.u()));
        // A file the guest names by a path on the system is read where its
        // fopen would read it; see guestSystemPath.
        auto moved = static_cast<CFURLRef>(guestSystemFileURL(url));
        give(url ? (void*)CGDataProviderCreateWithURL(moved ? moved : url) : nullptr);
        if (moved) CFRelease(moved);
        return true;
    }
    if (sym == "_CGDataProviderCopyData") {
        ++calls_;
        auto p = static_cast<CGDataProviderRef>(obj(a.u()));
        refreshGuestProvider(memory, p);
        give(p ? (void*)CGDataProviderCopyData(p) : nullptr);
        return true;
    }
    if (sym == "_CGDataProviderRelease" || sym == "_CGDataProviderRetain") {
        ++calls_;
        uint32_t h = a.u();
        if (auto p = static_cast<CGDataProviderRef>(obj(h))) {
            if (sym == "_CGDataProviderRetain") CGDataProviderRetain(p);
            else CGDataProviderRelease(p);
        }
        ret(sym == "_CGDataProviderRetain" ? h : 0);
        return true;
    }

    // ---------------------------------------------------------- CGFont
    //
    // A custom font, which a guest loads from its own bundle to draw its
    // score with. The metrics come back as `int` in font units on both sides,
    // so only the glyph and advance arrays cross -- and a CGGlyph is 16 bits
    // in either width, so that array is copied without conversion.
    if (sym == "_CGFontCreateWithDataProvider") {
        ++calls_;
        auto p = static_cast<CGDataProviderRef>(obj(a.u()));
        give(p ? (void*)CGFontCreateWithDataProvider(p) : nullptr);
        return true;
    }
    if (sym == "_CGFontCreateWithFontName") {
        ++calls_;
        auto name = static_cast<CFStringRef>(obj(a.u()));
        CGFontRef f = name ? CGFontCreateWithFontName(name) : nullptr;
        // A hidden family -- ".AppleSystemUIFont" -- is a name this system
        // hands out itself, as the family of the system font a guest asked
        // UIKit for, and CGFontCreateWithFontName does not know it. Core
        // Text does. A runtime that builds its text from the system font's
        // family name made no font at all and read through the null; on the
        // system of its day that family was Helvetica.
        if (!f && name && CFStringHasPrefix(name, CFSTR("."))) {
            if (CTFontRef ct = CTFontCreateWithName(name, 0, nullptr)) {
                f = CTFontCopyGraphicsFont(ct, nullptr);
                CFRelease(ct);
            }
        }
        if (!f) f = retiredSystemFont(name);
        give((void*)f);
        return true;
    }
    // A font's table tags: an array of four-character codes, each held in the
    // array as itself and not as an object. Generated, the array went across
    // as an array of objects, so CFArrayGetValueAtIndex answered a handle for
    // each tag -- a word in the 0x4c000000s -- and a guest looking for 'glyf'
    // or 'CFF ' to decide how to read the font found neither, and built no
    // font. Noted as an array of plain words, it answers the tags.
    if (sym == "_CGFontCopyTableTags" || sym == "_CTFontCopyAvailableTables") {
        ++calls_;
        CFArrayRef tags = nullptr;
        if (sym == "_CGFontCopyTableTags") {
            if (auto f = static_cast<CGFontRef>(obj(a.u()))) tags = CGFontCopyTableTags(f);
        } else {
            auto f = static_cast<CTFontRef>(obj(a.u()));
            const uint32_t options = a.u();
            if (f) tags = CTFontCopyAvailableTables(f, static_cast<CTFontTableOptions>(options));
        }
        if (tags) objc.noteHoldsPlainPointers(tags, false, true);
        give((void*)tags);
        return true;
    }
    if (sym == "_CGFontRetain" || sym == "_CGFontRelease") {
        ++calls_;
        uint32_t h = a.u();
        if (auto f = static_cast<CGFontRef>(obj(h))) {
            if (sym == "_CGFontRetain") CGFontRetain(f);
            else CGFontRelease(f);
        }
        ret(sym == "_CGFontRetain" ? h : 0);
        return true;
    }
    if (sym == "_CGFontGetAscent" || sym == "_CGFontGetDescent" ||
        sym == "_CGFontGetCapHeight" || sym == "_CGFontGetXHeight" ||
        sym == "_CGFontGetUnitsPerEm" || sym == "_CGFontGetLeading" ||
        sym == "_CGFontGetNumberOfGlyphs") {
        ++calls_;
        auto f = static_cast<CGFontRef>(obj(a.u()));
        int v = !f                                  ? 0
                : sym == "_CGFontGetAscent"         ? CGFontGetAscent(f)
                : sym == "_CGFontGetDescent"        ? CGFontGetDescent(f)
                : sym == "_CGFontGetCapHeight"      ? CGFontGetCapHeight(f)
                : sym == "_CGFontGetXHeight"        ? CGFontGetXHeight(f)
                : sym == "_CGFontGetUnitsPerEm"     ? CGFontGetUnitsPerEm(f)
                : sym == "_CGFontGetLeading"        ? CGFontGetLeading(f)
                : static_cast<int>(CGFontGetNumberOfGlyphs(f));
        ret(static_cast<uint32_t>(v));
        return true;
    }
    // One table of a font, of which the one of its characters is given with the
    // subtable every font had then. See character_table.mm.
    if (sym == "_CGFontCopyTableForTag" || sym == "_CTFontCopyTable") {
        ++calls_;
        void* const f = obj(a.u());
        const uint32_t tag = a.u();
        CFDataRef table = nullptr;
        if (f && sym == "_CGFontCopyTableForTag") table = CGFontCopyTableForTag(static_cast<CGFontRef>(f), tag);
        else if (f) table = CTFontCopyTable(static_cast<CTFontRef>(f), tag, static_cast<CTFontTableOptions>(a.u()));
        give((void*)(tag == 'cmap' ? withAPlainCharacterTable(table) : table));
        return true;
    }
    // CoreGraphics' private character-to-glyph map, which an app of 2010
    // reached past CoreText for, to lay its text out with. The same answer
    // through CoreText's public one, over a CTFont made of the CGFont.
    if (sym == "_CGFontGetGlyphsForUnichars") {
        ++calls_;
        auto f = static_cast<CGFontRef>(obj(a.u()));
        const uint32_t chars = a.u(), glyphs = a.u();
        const size_t count = a.u();
        const bool ok = f && count && count < (1u << 20) &&
                        memory.regionEnd(chars) >= chars + count * 2ull &&
                        memory.regionEnd(glyphs) >= glyphs + count * 2ull;
        bool all = false;
        if (ok) {
            std::vector<UniChar> in(count);
            memcpy(in.data(), memory.host(chars), count * 2);
            std::vector<CGGlyph> outg(count, 0);
            if (CTFontRef ct = CTFontCreateWithGraphicsFont(f, 12, nullptr, nullptr)) {
                all = CTFontGetGlyphsForCharacters(ct, in.data(), outg.data(), static_cast<CFIndex>(count));
                CFRelease(ct);
            }
            memory.writeBytes(glyphs, outg.data(), count * 2);
        }
        ret(all ? 1 : 0);
        return true;
    }
    // Glyphs in, advances out, both the guest's arrays and both sized by the
    // count between them. The out array is written only when the whole span is
    // inside one region, because a partial write here is a run of glyphs laid
    // out on top of each other rather than a fault.
    if (sym == "_CGFontGetGlyphAdvances") {
        ++calls_;
        auto f = static_cast<CGFontRef>(obj(a.u()));
        uint32_t glyphs = a.u();
        size_t count = a.u();
        uint32_t out = a.u();
        bool in_ok = glyphs && count &&
                     memory.regionEnd(glyphs) >= glyphs + count * 2ull;
        bool out_ok = out && count && memory.regionEnd(out) >= out + count * 4ull;
        if (f && in_ok && out_ok) {
            std::vector<CGGlyph> g(count);
            memcpy(g.data(), memory.host(glyphs), count * 2);
            std::vector<int> adv(count, 0);
            CGFontGetGlyphAdvances(f, g.data(), count, adv.data());
            memory.writeBytes(out, adv.data(), count * 4);
        }
        ret(f && in_ok && out_ok);
        return true;
    }
    // And their boxes, in the same font units, into the guest's array of
    // CGRects -- four floats each at the guest's width, against the host's
    // four doubles. A guest lays its labels out with these.
    if (sym == "_CGFontGetGlyphBBoxes") {
        ++calls_;
        auto f = static_cast<CGFontRef>(obj(a.u()));
        uint32_t glyphs = a.u();
        size_t count = a.u();
        uint32_t out = a.u();
        bool in_ok = glyphs && count &&
                     memory.regionEnd(glyphs) >= glyphs + count * 2ull;
        bool out_ok = out && count && memory.regionEnd(out) >= out + count * 16ull;
        bool done = false;
        if (f && in_ok && out_ok) {
            std::vector<CGGlyph> g(count);
            memcpy(g.data(), memory.host(glyphs), count * 2);
            std::vector<CGRect> boxes(count, CGRectZero);
            done = CGFontGetGlyphBBoxes(f, g.data(), count, boxes.data());
            if (done) {
                std::vector<float> narrow(count * 4);
                for (size_t i = 0; i < count; ++i) {
                    narrow[i * 4 + 0] = static_cast<float>(boxes[i].origin.x);
                    narrow[i * 4 + 1] = static_cast<float>(boxes[i].origin.y);
                    narrow[i * 4 + 2] = static_cast<float>(boxes[i].size.width);
                    narrow[i * 4 + 3] = static_cast<float>(boxes[i].size.height);
                }
                memory.writeBytes(out, narrow.data(), count * 16);
            }
        }
        ret(done);
        return true;
    }
    // The pre-CoreText drawing path: CGContextSetFont, CGContextSetFontSize
    // and the three shows of glyphs that draw with them,
    // CGContextShowGlyphsAtPoint, ...AtPositions and ...WithAdvances.
    //
    // CGContextShowGlyphsAtPoint is marked "no longer supported" since iOS 7,
    // and for a long time that was taken here to mean it draws nothing: the
    // font and its size were recorded and the show was re-expressed as
    // CoreText. It still links and it still draws, so the five go to the OS
    // as the guest made them; the CoreText drawing is behind
    // IOS32_OLD_GLYPHS=ours. See oldGlyphs in cg_bridge.mm.
    if (oldGlyphs(sym, interpreter, memory, objc)) return true;

    // ---------------------------------------------------------- CGImage
    //
    // Eleven arguments, of which only the decode array crosses: it is one
    // float pair per colour component, and null -- which is what every caller
    // here passes -- means the identity mapping.
    if (sym == "_CGImageCreate") {
        ++calls_;
        size_t w = a.u(), h = a.u(), bpc = a.u(), bpp = a.u(), bpr = a.u();
        auto space = static_cast<CGColorSpaceRef>(obj(a.u()));
        CGBitmapInfo info = a.u();
        auto provider = static_cast<CGDataProviderRef>(obj(a.u()));
        uint32_t decode = a.u();
        bool interpolate = a.u() != 0;
        auto intent = static_cast<CGColorRenderingIntent>(a.u());
        std::vector<CGFloat> dv;
        size_t pairs = space ? CGColorSpaceGetNumberOfComponents(space) * 2 : 0;
        if (decode && pairs &&
            memory.regionEnd(decode) >= decode + pairs * 4ull) {
            dv.resize(pairs);
            for (size_t i = 0; i < pairs; ++i) {
                dv[i] = memory.read<float>(decode + static_cast<uint32_t>(i * 4));
            }
        }
        // The provider the image is made from, where it is not the guest's
        // own as it stands: one the guest said was shorter than its image
        // reads (see guestProviderAtLeast), or a pixel with a byte that is
        // skipped -- said so, or made so below -- whose image reads a copy
        // with that byte 0xFF (see SkipPad). Whichever the image reads has
        // what the guest's buffer holds now.
        CGDataProviderRef longer =
            imageProvider(memory, provider, w, h, bpc, bpp, bpr, pairs / 2, info);
        CGImageRef made = provider ? CGImageCreate(w, h, bpc, bpp, bpr, space, info,
                                                   longer ? longer : provider,
                                                   dv.empty() ? nullptr : dv.data(),
                                                   interpolate, intent)
                                   : nullptr;
        // No alpha, and more bits a pixel than its components fill: the
        // iPhone's Core Graphics took the spare byte for padding, and today's
        // refuses the pair and answers NULL. One engine makes every frame
        // that way -- 32 bits of RGB, bitmap info 0 -- and hands the image to
        // an image view, which then showed nothing at all. Asked again as
        // the padded form, the padding last, with the byte order kept.
        const size_t comps = space ? CGColorSpaceGetNumberOfComponents(space) : 0;
        const bool padded = (info & kCGBitmapAlphaInfoMask) == kCGImageAlphaNone && comps &&
                            bpp > bpc * comps;
        if (!made && provider && padded) {
            made = CGImageCreate(w, h, bpc, bpp, bpr, space,
                                 (info & ~kCGBitmapAlphaInfoMask) | kCGImageAlphaNoneSkipLast,
                                 longer ? longer : provider, dv.empty() ? nullptr : dv.data(),
                                 interpolate, intent);
        }
        if (!made && provider) {
            // Said once a session, with what was asked: an image refused here
            // is a picture that is never on the screen, and nothing else says so.
            if (!image_refusal_said_) {
                image_refusal_said_ = true;
                NSLog(@"ios32: CGImageCreate refused %zux%zu, %zu bits a component, %zu a "
                      @"pixel, %zu a row, %zu components, bitmap info 0x%x",
                      w, h, bpc, bpp, bpr, comps, (unsigned)info);
            }
        }
        give(made);
        if (longer) CGDataProviderRelease(longer);
        return true;
    }
    // The same call with the colour taken out. A mask has one component, so
    // its decode array is a single pair rather than one per component, and
    // there is no colour space argument at all.
    //
    // Generated for nothing, because the array is CGFloat: the guest's is a
    // pair of floats and the host's a pair of doubles, which is the whole of
    // why the generator refused it -- see `pointee differs between the two
    // parses` in docs/generated_bridges_refused.txt, where _CGImageCreate's own
    // siblings sit for the same reason.
    //
    // A guest that builds its menu rows through a mask stops there without it.
    // Where the sound a row plays comes before the mask, what a person sees is
    // a button that answers and then does nothing.
    if (sym == "_CGImageMaskCreate") {
        ++calls_;
        size_t w = a.u(), h = a.u(), bpc = a.u(), bpp = a.u(), bpr = a.u();
        auto provider = static_cast<CGDataProviderRef>(obj(a.u()));
        refreshGuestProvider(memory, provider);
        uint32_t decode = a.u();
        bool interpolate = a.u() != 0;
        CGFloat dv[2] = {0, 0};
        const bool given = decode && memory.regionEnd(decode) >= decode + 8ull;
        if (given) {
            dv[0] = memory.read<float>(decode);
            dv[1] = memory.read<float>(decode + 4);
        }
        give(provider ? (void*)CGImageMaskCreate(w, h, bpc, bpp, bpr, provider,
                                                 given ? dv : nullptr,
                                                 interpolate)
                      : nullptr);
        return true;
    }
    if (sym == "_CGImageCreateWithImageInRect") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        CGRect r = rect();
        CGImageRef part = img ? CGImageCreateWithImageInRect(img, r) : nullptr;
        if (part) {
            const CGRect whole = CGRectMake(0, 0, CGImageGetWidth(img), CGImageGetHeight(img));
            const CGRect its = CGRectIntersection(CGRectIntegral(r), whole);
            partOfImage(part, img, static_cast<size_t>(its.origin.x), static_cast<size_t>(its.origin.y));
        }
        give((void*)part);
        return true;
    }
    if (sym == "_CGImageCreateCopyWithColorSpace") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        auto space = static_cast<CGColorSpaceRef>(obj(a.u()));
        give(img && space ? (void*)CGImageCreateCopyWithColorSpace(img, space)
                          : nullptr);
        return true;
    }
    if (sym == "_CGImageGetBitmapInfo" || sym == "_CGImageGetBitsPerPixel" ||
        sym == "_CGImageGetRenderingIntent") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        uint32_t v = !img                              ? 0
                     : sym == "_CGImageGetBitmapInfo"  ? guestBitmapInfo(CGImageGetBitmapInfo(img))
                     : sym == "_CGImageGetBitsPerPixel"
                         ? static_cast<uint32_t>(CGImageGetBitsPerPixel(img))
                         : static_cast<uint32_t>(CGImageGetRenderingIntent(img));
        ret(v);
        return true;
    }
    if (sym == "_CGImageGetDataProvider") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        give(img ? (void*)CGImageGetDataProvider(img) : nullptr);
        return true;
    }
    if (sym == "_CGColorSpaceGetModel" ||
        sym == "_CGColorSpaceGetNumberOfComponents") {
        ++calls_;
        auto space = static_cast<CGColorSpaceRef>(obj(a.u()));
        if (!space) {
            // kCGColorSpaceModelUnknown is -1, and a caller switching on the
            // model has no arm for a space it never made.
            ret(sym == "_CGColorSpaceGetModel" ? static_cast<uint32_t>(-1) : 0);
        } else {
            ret(sym == "_CGColorSpaceGetModel"
                    ? static_cast<uint32_t>(CGColorSpaceGetModel(space))
                    : static_cast<uint32_t>(
                          CGColorSpaceGetNumberOfComponents(space)));
        }
        return true;
    }

    // ------------------------------------------------------------- CGRect
    //
    // Inline functions in a modern SDK's headers, but a binary compiled against
    // the 3.0 one calls them out of line, so they have to exist here.
    if (sym == "_CGRectGetMinX" || sym == "_CGRectGetMinY" ||
        sym == "_CGRectGetMidX" || sym == "_CGRectGetMidY" ||
        sym == "_CGRectGetMaxX" || sym == "_CGRectGetMaxY" ||
        sym == "_CGRectGetWidth" || sym == "_CGRectGetHeight") {
        ++calls_;
        CGRect r = rect();
        retf(sym == "_CGRectGetMinX"    ? CGRectGetMinX(r)
             : sym == "_CGRectGetMinY"  ? CGRectGetMinY(r)
             : sym == "_CGRectGetMidX"  ? CGRectGetMidX(r)
             : sym == "_CGRectGetMidY"  ? CGRectGetMidY(r)
             : sym == "_CGRectGetMaxX"  ? CGRectGetMaxX(r)
             : sym == "_CGRectGetMaxY"  ? CGRectGetMaxY(r)
             : sym == "_CGRectGetWidth" ? CGRectGetWidth(r)
                                        : CGRectGetHeight(r));
        return true;
    }
    if (sym == "_CGRectIsEmpty") {
        ++calls_;
        ret(CGRectIsEmpty(rect()));
        return true;
    }
