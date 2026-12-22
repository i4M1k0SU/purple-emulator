// Part of core/src/bridge/cg_bridge.mm: CgBridge::call()'s chain: colour spaces, bitmap contexts, patterns, PDF, and a context's drawing state.
    // ------------------------------------------------------- CoreGraphics
    if (sym == "_CGColorSpaceCreateDeviceRGB") {
        ++calls_;
        give(CGColorSpaceCreateDeviceRGB());
        return true;
    }
    if (sym == "_CGColorSpaceCreateDeviceGray") {
        ++calls_;
        give(CGColorSpaceCreateDeviceGray());
        return true;
    }
    // By name: the device's space of the name's model, or nothing for a name
    // iOS 9.0 did not have; see CgBridge::namedColorSpace.
    if (sym == "_CGColorSpaceCreateWithName") {
        ++calls_;
        give(namedColorSpace(own(a.u())));
        return true;
    }
    if (sym == "_CGBitmapContextGetBitmapInfo") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        ret(c ? guestBitmapInfo(CGBitmapContextGetBitmapInfo(c)) : 0);
        return true;
    }
    if (sym == "_CGColorSpaceRelease") {
        ++calls_;
        if (void* p = obj(a.u())) CGColorSpaceRelease(static_cast<CGColorSpaceRef>(p));
        return true;
    }
    if (sym == "_CGBitmapContextCreate") {
        ++calls_;
        uint32_t data = a.u();
        size_t w = a.u(), h = a.u(), bpc = a.u(), bpr = a.u();
        CGColorSpaceRef cs = static_cast<CGColorSpaceRef>(obj(a.u()));
        CGBitmapInfo info = a.u();
        // A non-null buffer stays where it is: the guest allocated it and will
        // hand the same bytes to glTexImage2D afterwards. A row that is not a
        // whole number of pixels is refused today and was not then; see
        // CgBridge::wholePixelRow. A pixel format iOS made no context in is
        // refused, as there; see CgBridge::iosMakesBitmapContext.
        CGContextRef made = static_cast<CGContextRef>(
            bitmapContext(data ? memory.host(data) : nullptr, w, h, bpc, bpr, (void*)cs, info));
        // Remembered so the getter below has a guest address to answer with.
        // Only for the contexts the guest gave the bytes for -- there is no
        // guest address for bytes CoreGraphics allocated itself.
        if (made && data) bitmap_bytes_[made] = data;
        give(made);
        return true;
    }
    // The same with a callback for the bytes, which CoreGraphics makes once
    // the context is gone: (info, data), both the guest's own words. A context
    // the guest gave no bytes for has CoreGraphics' own, and the callback is
    // still made with the null the guest passed.
    if (sym == "_CGBitmapContextCreateWithData") {
        ++calls_;
        uint32_t data = a.u();
        size_t w = a.u(), h = a.u(), bpc = a.u(), bpr = a.u();
        CGColorSpaceRef cs = static_cast<CGColorSpaceRef>(obj(a.u()));
        CGBitmapInfo info = a.u();
        const uint32_t release = a.u(), release_info = a.u();
        BitmapRelease* rec = release ? new BitmapRelease{&objc, release, release_info, data} : nullptr;
        auto create = [&](size_t row) {
            return CGBitmapContextCreateWithData(
                data ? memory.host(data) : nullptr, w, h, bpc, row, cs, info,
                rec ? [](void* i, void*) {
                    auto* r = static_cast<BitmapRelease*>(i);
                    std::string why;
                    if (!r->bridge->callGuestPointer(r->fn, {r->info, r->data}, {}, nullptr, &why))
                        NSLog(@"ios32: a bitmap context's release callback FAILED: %s", why.c_str());
                    delete r;
                } : nullptr,
                rec);
        };
        // Nothing in a pixel format iOS has no context of, as the call above.
        CGContextRef made = iosMakesBitmapContext(bpc, (void*)cs, info) ? create(bpr) : nullptr;
        // Refused for a row that is not whole pixels, as the call above is.
        if (!made && iosMakesBitmapContext(bpc, (void*)cs, info))
            if (const size_t whole = wholePixelRow(w, bpc, bpr, (void*)cs, info)) made = create(whole);
        if (!made) delete rec;
        if (made && data) bitmap_bytes_[made] = data;
        give(made);
        return true;
    }
    // A pattern: (info, bounds, matrix, xStep, yStep, tiling, isColored,
    // callbacks), the rect and the transform by value, and callbacks that are
    // guest code. CoreGraphics draws a cell when a fill asks for one -- inside
    // the guest's own drawing call -- so the draw callback is entered with the
    // guest's info and the context, and the release callback when the
    // pattern goes.
    if (sym == "_CGPatternCreate") {
        ++calls_;
        const uint32_t info = a.u();
        const CGFloat bx = a.cgf(), by = a.cgf(), bw = a.cgf(), bh = a.cgf();
        const CGAffineTransform m = xform();
        const CGFloat xstep = a.cgf(), ystep = a.cgf();
        const CGPatternTiling tiling = static_cast<CGPatternTiling>(a.u());
        const bool colored = (a.u() & 0xFF) != 0;
        const uint32_t cb = a.u();
        if (!cb || memory.regionEnd(cb) < uint64_t(cb) + 12) { ret(0); return true; }
        auto* rec = new PatternCallbacks{&objc, memory.read<uint32_t>(cb + 4), memory.read<uint32_t>(cb + 8), info};
        const CGPatternCallbacks host{0,
                                      [](void* i, CGContextRef c) {
                                          auto* r = static_cast<PatternCallbacks*>(i);
                                          if (!r->draw) return;
                                          std::string why;
                                          if (!r->bridge->callGuestPointer(r->draw, {r->info, r->bridge->handleFor((void*)c)},
                                                                    {}, nullptr, &why))
                                              NSLog(@"ios32: a pattern's draw callback FAILED: %s", why.c_str());
                                      },
                                      [](void* i) {
                                          auto* r = static_cast<PatternCallbacks*>(i);
                                          std::string why;
                                          if (r->release) r->bridge->callGuestPointer(r->release, {r->info}, {}, nullptr, &why);
                                          delete r;
                                      }};
        CGPatternRef made = CGPatternCreate(rec, CGRectMake(bx, by, bw, bh), m, xstep, ystep, tiling, colored, &host);
        if (!made) delete rec;
        give(made);
        return true;
    }
    // A colour of a pattern: (space, pattern, components), the components as
    // many CGFloats as the pattern space's base has, plus alpha.
    if (sym == "_CGColorCreateWithPattern") {
        ++calls_;
        auto cs = static_cast<CGColorSpaceRef>(obj(a.u()));
        auto pattern = static_cast<CGPatternRef>(obj(a.u()));
        const uint32_t at = a.u();
        CGColorSpaceRef base = cs ? CGColorSpaceGetBaseColorSpace(cs) : nullptr;
        const size_t n = (base ? CGColorSpaceGetNumberOfComponents(base) : 0) + 1;
        std::vector<CGFloat> comps(n, 1.0);
        if (at && memory.regionEnd(at) >= uint64_t(at) + 4 * n)
            for (size_t i = 0; i < n; ++i) comps[i] = memory.read<float>(at + 4 * static_cast<uint32_t>(i));
        give(cs && pattern ? (void*)CGColorCreateWithPattern(cs, pattern, comps.data()) : nullptr);
        return true;
    }
    // ---- the colour spaces made from numbers: white and black points,
    // gammas, matrices and ranges, every one CGFloats through a pointer.
    auto cgfloats = [&](uint32_t at, size_t n, CGFloat* out) -> bool {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 4 * n) return false;
        for (size_t i = 0; i < n; ++i) out[i] = memory.read<float>(at + 4 * static_cast<uint32_t>(i));
        return true;
    };
    if (sym == "_CGColorSpaceCreateCalibratedGray" || sym == "_CGColorSpaceCreateCalibratedRGB" ||
        sym == "_CGColorSpaceCreateLab" || sym == "_CGColorSpaceCreateICCBased" || sym == "_CGColorSpaceCreateDeviceN") {
        ++calls_;
        CGFloat white[3] = {0.9505, 1.0, 1.089}, black[3] = {0, 0, 0};
        if (sym == "_CGColorSpaceCreateICCBased") {
            const uint32_t n = a.u(), range_at = a.u();
            auto profile = static_cast<CGDataProviderRef>(obj(a.u()));
            auto alt = static_cast<CGColorSpaceRef>(obj(a.u()));
            std::vector<CGFloat> range(2 * n);
            const bool has_range = n && cgfloats(range_at, 2 * n, range.data());
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            give(profile ? (void*)CGColorSpaceCreateICCBased(n, has_range ? range.data() : nullptr, profile, alt) : nullptr);
#pragma clang diagnostic pop
            return true;
        }
        if (sym == "_CGColorSpaceCreateDeviceN") {
            // Not public, and its tint transform would be guest code: refused.
            give(nullptr);
            return true;
        }
        const uint32_t white_at = a.u(), black_at = a.u();
        cgfloats(white_at, 3, white);
        cgfloats(black_at, 3, black);
        if (sym == "_CGColorSpaceCreateCalibratedGray") {
            const CGFloat gamma = a.cgf();
            give((void*)CGColorSpaceCreateCalibratedGray(white, black, gamma));
            return true;
        }
        if (sym == "_CGColorSpaceCreateLab") {
            CGFloat range[4] = {-100, 100, -100, 100};
            cgfloats(a.u(), 4, range);
            give((void*)CGColorSpaceCreateLab(white, black, range));
            return true;
        }
        CGFloat gamma[3] = {1, 1, 1}, matrix[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
        cgfloats(a.u(), 3, gamma);
        cgfloats(a.u(), 9, matrix);
        give((void*)CGColorSpaceCreateCalibratedRGB(white, black, gamma, matrix));
        return true;
    }
    if (sym == "_CGContextSetFillPattern" || sym == "_CGContextSetStrokePattern") {
        // The pattern colour's components: as many as the pattern space's
        // base has, and alpha. The stroke's is the fill's, for the outline.
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        auto pattern = static_cast<CGPatternRef>(obj(a.u()));
        const uint32_t at = a.u();
        if (!c || !pattern) return true;
        // How many the context's pattern space wants is the context's to
        // know and not to say, so as many as any space has are read --
        // four and alpha -- of those the guest's memory holds, and
        // CoreGraphics reads the ones it needs.
        std::vector<CGFloat> comps(5, 1.0);
        for (size_t i = 0; i < comps.size() && at && memory.regionEnd(at) >= uint64_t(at) + 4 * (i + 1); ++i)
            comps[i] = memory.read<float>(at + 4 * static_cast<uint32_t>(i));
        if (sym == "_CGContextSetStrokePattern") CGContextSetStrokePattern(c, pattern, comps.data());
        else CGContextSetFillPattern(c, pattern, comps.data());
        return true;
    }
    if (sym == "_CGContextSetInterpolationQualityRange" || sym == "_CGFontIndexMapGetValues") {
        // Private, and a preference rather than a question: taken.
        ++calls_;
        return true;
    }
    if (sym == "_CGFontGetGlyphsForCIDs" || sym == "_CGPatternCreateWithImage") {
        ++calls_;
        ret(0);
        return true;
    }
    if (sym == "_CGDataConsumerCreate") {
        // (info, callbacks): putBytes and release, guest code, entered while
        // CoreGraphics writes -- inside the guest's own call -- with the bytes
        // in a guest copy.
        ++calls_;
        const uint32_t info = a.u(), cb = a.u();
        if (!cb || memory.regionEnd(cb) < uint64_t(cb) + 8) { ret(0); return true; }
        auto* rec = new BitmapRelease{&objc, memory.read<uint32_t>(cb), memory.read<uint32_t>(cb + 4), info};
        const CGDataConsumerCallbacks host{
            [](void* i, const void* buf, size_t n) -> size_t {
                auto* r = static_cast<BitmapRelease*>(i);
                if (!r->fn || !n) return n;
                GuestHeap& heap = r->bridge->libc().heap();
                const uint32_t g = heap.alloc(static_cast<uint32_t>(n));
                if (!g) return 0;
                memcpy(r->bridge->memory().host(g), buf, n);
                uint64_t got = 0;
                std::string why;
                const bool ok = r->bridge->callGuestPointer(r->fn, {r->data, g, static_cast<uint32_t>(n)}, {}, &got, &why);
                heap.free(g);
                return ok ? static_cast<uint32_t>(got) : 0;
            },
            [](void* i) {
                auto* r = static_cast<BitmapRelease*>(i);
                std::string why;
                if (r->info) r->bridge->callGuestPointer(r->info, {r->data}, {}, nullptr, &why);
                delete r;
            }};
        CGDataConsumerRef made = CGDataConsumerCreate(rec, &host);
        if (!made) delete rec;
        give(made);
        return true;
    }
    if (sym == "_CGPathCreateWithRoundedRect") {
        ++calls_;
        const CGFloat x = a.cgf(), y = a.cgf(), w = a.cgf(), h = a.cgf();
        const CGFloat cw = a.cgf(), ch = a.cgf();
        // Six guest CGFloats through a pointer, null for the identity.
        const uint32_t m_at = a.u();
        CGAffineTransform m = CGAffineTransformIdentity;
        CGFloat mv[6];
        const bool has_m = cgfloats(m_at, 6, mv);
        if (has_m) m = CGAffineTransformMake(mv[0], mv[1], mv[2], mv[3], mv[4], mv[5]);
        const CGRect r = CGRectMake(x, y, w, h);
        // CoreGraphics asserts the corners fit; a guest asking for more than
        // half a side is given the most that does.
        const CGFloat cwf = std::min(cw, CGRectGetWidth(r) / 2), chf = std::min(ch, CGRectGetHeight(r) / 2);
        give((void*)CGPathCreateWithRoundedRect(r, std::max<CGFloat>(cwf, 0), std::max<CGFloat>(chf, 0), has_m ? &m : nullptr));
        return true;
    }
    if (sym == "_CGPathGetGeometricBoundingBox") {
        // A rect back through the caller's room in r0.
        ++calls_;
        const uint32_t out = a.u();
        auto path = static_cast<CGPathRef>(obj(a.u()));
        const CGRect b = path ? CGPathGetPathBoundingBox(path) : CGRectNull;
        const float f[4] = {(float)b.origin.x, (float)b.origin.y, (float)b.size.width, (float)b.size.height};
        if (out && memory.regionEnd(out) >= uint64_t(out) + 16) memory.writeBytes(out, f, 16);
        ret(out);
        return true;
    }
    // ---- PDF objects: an integer is a long and a real a CGFloat, both a
    // word here; a name is a C string inside the document, mirrored into a
    // guest cell per name and kept, as the document keeps its own (see
    // pdfNameCell, which CGPDFObjectGetValue in foundation() asks as well).
    auto pdfName = [&](const char* name) -> uint32_t { return pdfNameCell(name, objc, memory); };
    if (sym == "_CGPDFDictionaryGetInteger" || sym == "_CGPDFDictionaryGetNumber" || sym == "_CGPDFDictionaryGetName" ||
        sym == "_CGPDFDictionaryGetRect" || sym == "_CGPDFArrayGetInteger" || sym == "_CGPDFArrayGetNumber" ||
        sym == "_CGPDFArrayGetName" || sym == "_CGPDFScannerPopInteger" || sym == "_CGPDFScannerPopNumber" ||
        sym == "_CGPDFScannerPopName") {
        ++calls_;
        const bool dict = sym == "_CGPDFDictionaryGetInteger" || sym == "_CGPDFDictionaryGetNumber" ||
                          sym == "_CGPDFDictionaryGetName" || sym == "_CGPDFDictionaryGetRect";
        const bool array = sym == "_CGPDFArrayGetInteger" || sym == "_CGPDFArrayGetNumber" || sym == "_CGPDFArrayGetName";
        const bool integer = sym == "_CGPDFDictionaryGetInteger" || sym == "_CGPDFArrayGetInteger" || sym == "_CGPDFScannerPopInteger";
        const bool number = sym == "_CGPDFDictionaryGetNumber" || sym == "_CGPDFArrayGetNumber" || sym == "_CGPDFScannerPopNumber";
        const bool rect = sym == "_CGPDFDictionaryGetRect";
        void* o = obj(a.u());
        std::string key;
        size_t index = 0;
        if (dict) {
            const uint32_t k = a.u();
            if (k && memory.isMapped(k)) key = reinterpret_cast<const char*>(memory.host(k));
        }
        if (array) index = a.u();
        const uint32_t out = a.u();
        const bool room = out && memory.regionEnd(out) >= uint64_t(out) + (rect ? 16 : 4);
        bool ok = false;
        if (o && integer) {
            CGPDFInteger v = 0;
            ok = dict ? CGPDFDictionaryGetInteger((CGPDFDictionaryRef)o, key.c_str(), &v)
                 : array ? CGPDFArrayGetInteger((CGPDFArrayRef)o, index, &v)
                         : CGPDFScannerPopInteger((CGPDFScannerRef)o, &v);
            if (ok && room) memory.write<int32_t>(out, static_cast<int32_t>(v));
        } else if (o && number) {
            CGPDFReal v = 0;
            ok = dict ? CGPDFDictionaryGetNumber((CGPDFDictionaryRef)o, key.c_str(), &v)
                 : array ? CGPDFArrayGetNumber((CGPDFArrayRef)o, index, &v)
                         : CGPDFScannerPopNumber((CGPDFScannerRef)o, &v);
            if (ok && room) memory.write<float>(out, static_cast<float>(v));
        } else if (o && rect) {
            // A rect is an array of four numbers under the key.
            CGPDFArrayRef arr = nullptr;
            CGPDFReal v[4] = {};
            ok = CGPDFDictionaryGetArray((CGPDFDictionaryRef)o, key.c_str(), &arr) && arr && CGPDFArrayGetCount(arr) >= 4;
            for (size_t i = 0; ok && i < 4; ++i) ok = CGPDFArrayGetNumber(arr, i, &v[i]);
            if (ok && room) {
                const float f[4] = {(float)std::min(v[0], v[2]), (float)std::min(v[1], v[3]), (float)std::fabs(v[2] - v[0]),
                                    (float)std::fabs(v[3] - v[1])};
                memory.writeBytes(out, f, 16);
            }
        } else if (o) {
            const char* v = nullptr;
            ok = dict ? CGPDFDictionaryGetName((CGPDFDictionaryRef)o, key.c_str(), &v)
                 : array ? CGPDFArrayGetName((CGPDFArrayRef)o, index, &v)
                         : CGPDFScannerPopName((CGPDFScannerRef)o, &v);
            if (ok && room) memory.write<uint32_t>(out, pdfName(v));
        }
        ret(ok ? 1 : 0);
        return true;
    }
    // Each key and value of a dictionary, to a function of the guest's: the
    // key a C string in a cell of its own as a name is (the document's own
    // bytes are not the guest's to read), the value the object as a token,
    // as CGPDFDictionaryGetObject answers it. The pairs are taken first and
    // the guest entered once per pair, in the order CoreGraphics gave them.
    if (sym == "_CGPDFDictionaryApplyFunction") {
        ++calls_;
        auto dict = (CGPDFDictionaryRef)obj(a.u());
        const uint32_t fn = a.u(), info = a.u();
        if (!dict || !fn) return true;
        std::vector<std::pair<std::string, CGPDFObjectRef>> pairs;
        CGPDFDictionaryApplyFunction(
            dict,
            [](const char* key, CGPDFObjectRef value, void* into) {
                static_cast<std::vector<std::pair<std::string, CGPDFObjectRef>>*>(into)->emplace_back(
                    key ? key : "", value);
            },
            &pairs);
        for (const auto& [key, value] : pairs) {
            std::string why;
            if (!objc.callGuestPointer(fn, {pdfName(key.c_str()), objc.handleFor((void*)value), info}, {},
                                       nullptr, &why)) {
                NSLog(@"ios32: CGPDFDictionaryApplyFunction callback failed: %s", why.c_str());
                break;
            }
        }
        return true;
    }
    if (sym == "_CGPDFStreamCopyData") {
        ++calls_;
        auto stream = (CGPDFStreamRef)obj(a.u());
        const uint32_t format_at = a.u();
        CGPDFDataFormat format = CGPDFDataFormatRaw;
        CFDataRef d = stream ? CGPDFStreamCopyData(stream, &format) : nullptr;
        if (format_at && memory.regionEnd(format_at) >= uint64_t(format_at) + 4)
            memory.write<uint32_t>(format_at, static_cast<uint32_t>(format));
        give((void*)d);
        return true;
    }
    if (sym == "_CGPDFStringGetBytePtr") {
        // The string's bytes, mirrored once per string; the length is
        // CGPDFStringGetLength's to say.
        ++calls_;
        auto str = (CGPDFStringRef)obj(a.u());
        const unsigned char* p = str ? CGPDFStringGetBytePtr(str) : nullptr;
        const size_t n = str ? CGPDFStringGetLength(str) : 0;
        if (!p) { ret(0); return true; }
        uint32_t& mirror = color_components_[str];
        if (!mirror) mirror = objc.allocGuest(n + 1);
        if (mirror) {
            memcpy(memory.host(mirror), p, n);
            memory.write<uint8_t>(mirror + static_cast<uint32_t>(n), 0);
        }
        ret(mirror);
        return true;
    }
    if (sym == "_CGPDFOperatorTableSetCallback") {
        // (table, operator, callback): a slot of the pool for each guest
        // callback, the same slot when the same one is registered again.
        ++calls_;
        auto table = (CGPDFOperatorTableRef)obj(a.u());
        const uint32_t name_at = a.u(), fn = a.u();
        if (!table || !name_at || !fn || !memory.isMapped(name_at)) return true;
        const std::string name(reinterpret_cast<const char*>(memory.host(name_at)));
        int slot = -1;
        for (int i = 0; i < g_pdf_operator_next; ++i)
            if (g_pdf_operator_slots[i].fn == fn && g_pdf_operator_slots[i].bridge == &objc) slot = i;
        if (slot < 0 && g_pdf_operator_next < kPdfOperatorSlots) {
            slot = g_pdf_operator_next++;
            g_pdf_operator_slots[slot] = {&objc, fn};
        }
        if (slot < 0) {
            NSLog(@"ios32: more PDF operator callbacks than %d; %s is not handed over", kPdfOperatorSlots, name.c_str());
            return true;
        }
        CGPDFOperatorTableSetCallback(table, name.c_str(), kPdfOperatorPool[static_cast<size_t>(slot)]);
        return true;
    }
    if (sym == "_CGPDFDocumentAuthenticateUserPassword") {
        // The private spelling of unlocking.
        ++calls_;
        auto doc = (CGPDFDocumentRef)obj(a.u());
        const uint32_t pw = a.u();
        ret(doc && pw && memory.isMapped(pw) && CGPDFDocumentUnlockWithPassword(doc, reinterpret_cast<const char*>(memory.host(pw))) ? 1 : 0);
        return true;
    }
    // The rest of CGPDF is CoreGraphics' private font and page machinery,
    // answered as having nothing to say.
    if (sym == "_CGPDFAdvancesGetHorizontalAdvance" || sym == "_CGPDFAdvancesGetVerticalAdvance" ||
        sym == "_CGPDFCMapGetCIDsForText" || sym == "_CGPDFCMapGetMaxUnicodes" || sym == "_CGPDFCMapGetUnicodesForIndex" ||
        sym == "_CGPDFDocumentGetDestination" || sym == "_CGPDFEncodingGetGlyphVector" ||
        sym == "_CGPDFEncodingGetUnicodesForIndex" || sym == "_CGPDFFontCreate" || sym == "_CGPDFFontDescriptorGetDictionary" ||
        sym == "_CGPDFFontDescriptorGetFlags" || sym == "_CGPDFFontGetAdvances" || sym == "_CGPDFFontGetCIDToGlyphMap" ||
        sym == "_CGPDFFontGetCMap" || sym == "_CGPDFFontGetEncoding" || sym == "_CGPDFFontGetFont" ||
        sym == "_CGPDFFontGetFontDescriptor" || sym == "_CGPDFFontGetFontMatrix" || sym == "_CGPDFFontGetName" ||
        sym == "_CGPDFFontGetROSUnicodeCMap" || sym == "_CGPDFFontGetToUnicodeCMap" || sym == "_CGPDFFontIsEmbedded" ||
        sym == "_CGPDFGetUnicharGuessForCID" || sym == "_CGPDFPageGetProperty") {
        ++calls_;
        ret(0);
        return true;
    }
    if (sym == "_CGPDFFontRetain" || sym == "_CGPDFFontRelease" || sym == "_CGPDFPageSetProperty" ||
        sym == "_CGPDFPageRemoveProperty") {
        ++calls_;
        ret(sym == "_CGPDFFontRetain" ? cpu.r[0] : 0);
        return true;
    }
    // A PDF context, onto a consumer or a URL, and a page of one: the media
    // box is four guest CGFloats through a pointer, and null means the
    // letter-sized page the header documents.
    auto mediaBox = [&](uint32_t at, CGRect* out) -> bool {
        if (!at || memory.regionEnd(at) < uint64_t(at) + 16) return false;
        *out = CGRectMake(memory.read<float>(at), memory.read<float>(at + 4), memory.read<float>(at + 8),
                          memory.read<float>(at + 12));
        return true;
    };
    if (sym == "_CGPDFContextCreate" || sym == "_CGPDFContextCreateWithURL") {
        ++calls_;
        void* target = obj(a.u());
        CGRect box;
        const bool has_box = mediaBox(a.u(), &box);
        auto info = static_cast<CFDictionaryRef>(obj(a.u()));
        CGContextRef made = nullptr;
        if (target && sym == "_CGPDFContextCreate")
            made = CGPDFContextCreate(static_cast<CGDataConsumerRef>(target), has_box ? &box : nullptr, info);
        else if (target)
            made = CGPDFContextCreateWithURL(static_cast<CFURLRef>(target), has_box ? &box : nullptr, info);
        give(made);
        return true;
    }
    if (sym == "_CGContextBeginPage") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGRect box;
        const bool has_box = mediaBox(a.u(), &box);
        if (c) CGContextBeginPage(c, has_box ? &box : nullptr);
        return true;
    }
    // Where those bytes are, asked by a guest that is about to walk them.
    //
    // Answerable only for a context the guest gave the buffer for, because the
    // answer has to be an address in the guest's own space and bytes
    // CoreGraphics allocated have none. Null is what such a caller reads -- a
    // guest that tests it gives up on its picture and goes on -- and it is a
    // far better answer than the one an unbridged import gives, which is to
    // stop the thread that asked.
    //
    // And a context UIKit made, which on iPhone OS 2 was the view's backing
    // store: a guest of the era can ask for its -drawRect: context's bytes and
    // write its frame into them, and given null it draws nothing at all. Its
    // bytes here are the host's, at the screen's scale, and no use to the
    // guest; so the guest is given a buffer of its own, the size of the view
    // in points at four bytes a pixel -- one per size, kept from frame to
    // frame as a backing store is -- and what it wrote is drawn into the
    // context when its -drawRect: or -drawLayer:inContext: returns (see
    // flushViewBytes).
    if (sym == "_CGBitmapContextGetData") {
        ++calls_;
        // The word's own object, and not a store made for the asking: a
        // guest that keeps its view's context only to write its bytes is
        // answered with bytes, as below, and its view is drawn as it was.
        void* ctx = own(a.u());
        auto it = bitmap_bytes_.find(ctx);
        if (it != bitmap_bytes_.end()) {
            ret(it->second);
            return true;
        }
        auto c = static_cast<CGContextRef>(ctx);
        uint32_t answer = 0;
        if (c && CFGetTypeID(c) == CGContextGetTypeID()) {
            // The view's size in points: the bitmap's pixels over the scale
            // where the context is a bitmap of its own, and otherwise the
            // clip, which for a -drawRect: context is the rect being drawn --
            // a view's context here is backed by a surface, not a bitmap, and
            // has no bytes or pixel size to ask for (measured: two games asked
            // for these bytes and neither was given any while this required
            // them).
            uint32_t w = 0, h = 0;
            if (CGBitmapContextGetData(c) && CGBitmapContextGetWidth(c)) {
                const CGAffineTransform m = CGContextGetCTM(c);
                const double scale = std::max(1.0, std::hypot(m.a, m.b));
                w = static_cast<uint32_t>(std::lround(CGBitmapContextGetWidth(c) / scale));
                h = static_cast<uint32_t>(std::lround(CGBitmapContextGetHeight(c) / scale));
            } else if (auto known = view_ctx_size_.find(ctx); known != view_ctx_size_.end()) {
                // The size it had when the guest was handed it, for a context
                // kept past its -drawRect:; see _UIGraphicsGetCurrentContext.
                w = known->second.first;
                h = known->second.second;
            } else {
                const CGRect clip = CGContextGetClipBoundingBox(c);
                if (!CGRectIsNull(clip) && !CGRectIsInfinite(clip)) {
                    w = static_cast<uint32_t>(std::lround(clip.origin.x + clip.size.width));
                    h = static_cast<uint32_t>(std::lround(clip.origin.y + clip.size.height));
                }
            }
            if (w && h && w <= 4096 && h <= 4096) {
                ViewBytes& vb = view_bytes_[{w, h}];
                if (!vb.guest) {
                    vb.guest = objc.allocGuest(static_cast<size_t>(w) * h * 4);
                    vb.w = w;
                    vb.h = h;
                    if (vb.guest) memset(memory.host(vb.guest), 0, static_cast<size_t>(w) * h * 4);
                    NSLog(@"ios32: a view's context was asked for its bytes; the guest writes "
                          @"%ux%u of its own at %#x, drawn back after its drawRect: "
                          @"or drawLayer:inContext:",
                          w, h, vb.guest);
                }
                if (vb.guest) {
                    vb.dirty = true;
                    view_bytes_ctx_[ctx] = {w, h};
                    view_bytes_memory_ = &memory;
                    answer = vb.guest;
                    // And whose view's they are, for a layer that displays
                    // them later (see flushLayerBytes).
                    if (auto v = ctx_view_.find(ctx); v != ctx_view_.end())
                        view_buffer_[v->second] = {w, h};
                }
            }
        }
        ret(answer);
        return true;
    }
    // What a bitmap context drew, as an image. The guest hands this to
    // glTexImage2D by way of the getters below rather than drawing it again.
    // Or draws it: a context over a frame the guest filled itself, with the
    // byte its format skips left zero, whose image is the frame its view
    // shows -- see SkipPad for what the host makes of that byte.
    if (sym == "_CGBitmapContextCreateImage") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        give((void*)createBitmapContextImage(c));
        return true;
    }
    // Everything a texture uploader measures the image with before it decides
    // what to allocate. cocos2d's -[Texture2D initWithImage:] asks all four:
    // the two sizes to pick a power-of-two box, the depth and the row stride to
    // pick between RGBA8888 and RGB565.
    if (sym == "_CGImageGetWidth" || sym == "_CGImageGetHeight" ||
        sym == "_CGImageGetBitsPerComponent" || sym == "_CGImageGetBytesPerRow") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        size_t n = !img                          ? 0
                   : sym == "_CGImageGetWidth"   ? CGImageGetWidth(img)
                   : sym == "_CGImageGetHeight"  ? CGImageGetHeight(img)
                   : sym == "_CGImageGetBitsPerComponent"
                       ? CGImageGetBitsPerComponent(img)
                       : CGImageGetBytesPerRow(img);
        ret(static_cast<uint32_t>(n));
        return true;
    }
    // The same enumerators in both address widths -- CGImageAlphaInfo is fixed
    // by the format, not by the pointer size -- so the answer travels as it is.
    // The same caller branches on it to decide whether the image has alpha at
    // all, and kCGImageAlphaNone is the honest answer about an image that is
    // not there.
    if (sym == "_CGImageGetAlphaInfo") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        ret(img ? CGImageGetAlphaInfo(img) : kCGImageAlphaNone);
        return true;
    }
    if (sym == "_CGContextDrawImage") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        // The rect travels as four guest words, in order, before the image.
        CGFloat x = a.cgf(), y = a.cgf(), w = a.cgf(), h = a.cgf();
        CGRect r = CGRectMake(x, y, w, h);
        auto img = static_cast<CGImageRef>(obj(a.u()));
        // An image over a guest buffer draws what the buffer holds now.
        if (img) refreshGuestProvider(memory, CGImageGetDataProvider(img));
        if (c && img) CGContextDrawImage(c, r, img);
        return true;
    }
    if (sym == "_CGImageGetColorSpace") {
        ++calls_;
        auto img = static_cast<CGImageRef>(obj(a.u()));
        give(img ? (void*)CGImageGetColorSpace(img) : nullptr);
        return true;
    }
    if (sym == "_CGImageRetain" || sym == "_CGImageRelease") {
        ++calls_;
        uint32_t h = a.u();
        if (auto img = static_cast<CGImageRef>(obj(h))) {
            if (sym == "_CGImageRetain") CGImageRetain(img);
            else CGImageRelease(img);
        }
        // Retain answers with what it was given, which the guest assigns.
        ret(sym == "_CGImageRetain" ? h : 0);
        return true;
    }
    if (sym == "_CGContextRelease") {
        ++calls_;
        if (void* p = own(a.u())) {
            forgetText(p);
            bitmap_bytes_.erase(p);
            CGContextRelease(static_cast<CGContextRef>(p));
        }
        return true;
    }
    if (sym == "_CGContextRetain") {
        ++calls_;
        if (void* p = own(a.u())) CGContextRetain(static_cast<CGContextRef>(p));
        return true;
    }
    if (sym == "_CGContextScaleCTM" || sym == "_CGContextTranslateCTM") {
        ++calls_;
        CGContextRef c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat x = a.cgf(), y = a.cgf();
        if (c) {
            if (sym == "_CGContextScaleCTM") CGContextScaleCTM(c, x, y);
            else CGContextTranslateCTM(c, x, y);
        }
        return true;
    }
    if (sym == "_CGContextClearRect" || sym == "_CGContextFillRect") {
        ++calls_;
        CGContextRef c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat x = a.cgf(), y = a.cgf(), w = a.cgf(), h = a.cgf();
        if (c) {
            CGRect r = CGRectMake(x, y, w, h);
            if (sym == "_CGContextClearRect") CGContextClearRect(c, r);
            else CGContextFillRect(c, r);
        }
        return true;
    }
    if (sym == "_CGContextSetRGBFillColor" || sym == "_CGContextSetRGBStrokeColor") {
        ++calls_;
        CGContextRef c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat r = a.cgf(), g = a.cgf(), b = a.cgf(), al = a.cgf();
        if (c) {
            if (sym == "_CGContextSetRGBFillColor") CGContextSetRGBFillColor(c, r, g, b, al);
            else CGContextSetRGBStrokeColor(c, r, g, b, al);
        }
        return true;
    }

    // Two components rather than four, and a device-gray context to put them
    // in: cocos2d renders a string into an 8-bit alpha bitmap and sets its ink
    // with this, so a text label that arrives white is drawn through here.
    if (sym == "_CGContextSetGrayFillColor") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat gray = a.cgf(), alpha = a.cgf();
        if (c) CGContextSetGrayFillColor(c, gray, alpha);
        return true;
    }

    // The path being built and the graphics state being stacked both live in
    // the context, and the context is the host's own, so none of this has to be
    // accumulated on this side and handed over at the fill.
    if (sym == "_CGContextBeginPath" || sym == "_CGContextClosePath" ||
        sym == "_CGContextFillPath" || sym == "_CGContextSaveGState" ||
        sym == "_CGContextRestoreGState" || sym == "_CGContextClip" ||
        sym == "_CGContextEOClip" || sym == "_CGContextEOFillPath" ||
        sym == "_CGContextStrokePath" || sym == "_CGContextFlush" ||
        sym == "_CGContextSynchronize") {
        ++calls_;
        if (auto c = static_cast<CGContextRef>(obj(a.u()))) {
            if (sym == "_CGContextBeginPath") CGContextBeginPath(c);
            else if (sym == "_CGContextClosePath") CGContextClosePath(c);
            else if (sym == "_CGContextFillPath") CGContextFillPath(c);
            else if (sym == "_CGContextSaveGState") CGContextSaveGState(c);
            else if (sym == "_CGContextClip") CGContextClip(c);
            else if (sym == "_CGContextEOClip") CGContextEOClip(c);
            else if (sym == "_CGContextEOFillPath") CGContextEOFillPath(c);
            else if (sym == "_CGContextStrokePath") CGContextStrokePath(c);
            else if (sym == "_CGContextFlush") CGContextFlush(c);
            else if (sym == "_CGContextSynchronize") CGContextSynchronize(c);
            else CGContextRestoreGState(c);
        }
        return true;
    }
    // One word after the context, and the meaning of that word is the host's
    // own enumerator in every case: CGPathDrawingMode, CGBlendMode,
    // CGTextDrawingMode and CGLineCap/Join are fixed by the format the API
    // describes, not by the pointer width, so the guest's value travels as it
    // is. Grouped because they are the same shape, not because they are
    // related: a caller of one is rarely a caller of the next.
    if (sym == "_CGContextDrawPath" || sym == "_CGContextSetBlendMode" ||
        sym == "_CGContextSetTextDrawingMode" ||
        sym == "_CGContextSetShouldAntialias" ||
        sym == "_CGContextSetInterpolationQuality" ||
        sym == "_CGContextSetLineCap" || sym == "_CGContextSetLineJoin") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        uint32_t v = a.u();
        if (c) {
            if (sym == "_CGContextDrawPath") {
                CGContextDrawPath(c, static_cast<CGPathDrawingMode>(v));
            } else if (sym == "_CGContextSetBlendMode") {
                CGContextSetBlendMode(c, static_cast<CGBlendMode>(v));
            } else if (sym == "_CGContextSetTextDrawingMode") {
                CGContextSetTextDrawingMode(c, static_cast<CGTextDrawingMode>(v));
            } else if (sym == "_CGContextSetShouldAntialias") {
                CGContextSetShouldAntialias(c, v != 0);
            } else if (sym == "_CGContextSetInterpolationQuality") {
                CGContextSetInterpolationQuality(
                    c, static_cast<CGInterpolationQuality>(v));
            } else if (sym == "_CGContextSetLineCap") {
                CGContextSetLineCap(c, static_cast<CGLineCap>(v));
            } else {
                CGContextSetLineJoin(c, static_cast<CGLineJoin>(v));
            }
        }
        return true;
    }
    if (sym == "_CGContextSetAlpha" || sym == "_CGContextSetMiterLimit" ||
        sym == "_CGContextSetFlatness") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat v = a.cgf();
        if (c) {
            if (sym == "_CGContextSetAlpha") CGContextSetAlpha(c, v);
            else if (sym == "_CGContextSetMiterLimit") CGContextSetMiterLimit(c, v);
            else CGContextSetFlatness(c, v);
        }
        return true;
    }
    // A transform by value: six guest words in declaration order, which is
    // what xform() reads. Both of these are how a view's own transform reaches
    // the context, so getting the field order wrong is a drawing that is
    // silently sheared rather than one that is missing.
    if (sym == "_CGContextConcatCTM" || sym == "_CGContextSetTextMatrix") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGAffineTransform t = xform();
        if (c) {
            if (sym == "_CGContextConcatCTM") {
                CGContextConcatCTM(c, t);
            } else {
                CGContextSetTextMatrix(c, t);
            }
        }
        return true;
    }
    if (sym == "_CGContextRotateCTM") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat angle = a.cgf();
        if (c) CGContextRotateCTM(c, angle);
        return true;
    }
    if (sym == "_CGContextGetCTM") {
        ++calls_;
        uint32_t out = a.u();
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGAffineTransform t = c ? CGContextGetCTM(c) : CGAffineTransformIdentity;
        stret(out, {t.a, t.b, t.c, t.d, t.tx, t.ty});
        return true;
    }
    // A colour as an object rather than as components. Nothing crosses by
    // value: a CGColorRef is a handle the guest got from UIColor.CGColor, so
    // both sides are naming the same host object.
    if (sym == "_CGContextSetFillColorWithColor" ||
        sym == "_CGContextSetStrokeColorWithColor") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        auto color = static_cast<CGColorRef>(obj(a.u()));
        if (c && color) {
            if (sym == "_CGContextSetFillColorWithColor") {
                CGContextSetFillColorWithColor(c, color);
            } else {
                CGContextSetStrokeColorWithColor(c, color);
            }
        }
        return true;
    }
    if (sym == "_CGContextAddArc") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat x = a.cgf(), y = a.cgf(), radius = a.cgf();
        CGFloat start = a.cgf(), end = a.cgf();
        int clockwise = a.i();
        if (c) CGContextAddArc(c, x, y, radius, start, end, clockwise);
        return true;
    }
    if (sym == "_CGContextAddEllipseInRect" || sym == "_CGContextStrokeRect" ||
        sym == "_CGContextClipToRect" || sym == "_CGContextFillEllipseInRect" ||
        sym == "_CGContextStrokeEllipseInRect") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGRect r = rect();
        if (c) {
            if (sym == "_CGContextAddEllipseInRect") CGContextAddEllipseInRect(c, r);
            else if (sym == "_CGContextStrokeRect") CGContextStrokeRect(c, r);
            else if (sym == "_CGContextClipToRect") CGContextClipToRect(c, r);
            else if (sym == "_CGContextFillEllipseInRect")
                CGContextFillEllipseInRect(c, r);
            else CGContextStrokeEllipseInRect(c, r);
        }
        return true;
    }
    // Every one of these reads its whole argument list before deciding whether
    // it has a context to use it on, because the reader's position is shared
    // state: stopping early would leave it pointing at the wrong word.
    if (sym == "_CGContextMoveToPoint" || sym == "_CGContextAddLineToPoint") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat x = a.cgf(), y = a.cgf();
        if (c) {
            if (sym == "_CGContextMoveToPoint") CGContextMoveToPoint(c, x, y);
            else CGContextAddLineToPoint(c, x, y);
        }
        return true;
    }
    if (sym == "_CGContextAddCurveToPoint") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat c1x = a.cgf(), c1y = a.cgf(), c2x = a.cgf(), c2y = a.cgf();
        CGFloat x = a.cgf(), y = a.cgf();
        if (c) CGContextAddCurveToPoint(c, c1x, c1y, c2x, c2y, x, y);
        return true;
    }
    if (sym == "_CGContextAddArcToPoint") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat x1 = a.cgf(), y1 = a.cgf(), x2 = a.cgf(), y2 = a.cgf();
        CGFloat radius = a.cgf();
        if (c) CGContextAddArcToPoint(c, x1, y1, x2, y2, radius);
        return true;
    }
    if (sym == "_CGContextAddRect") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGRect r = rect();
        if (c) CGContextAddRect(c, r);
        return true;
    }
    // A run of CGPoints belonging to the guest, two floats each where the host
    // wants two doubles, so the whole run is copied rather than pointed at. The
    // count is the guest's, so the span is bounded first, and a run that is not
    // there is simply not drawn: a bad length is a lost line, not a lost app.
    if (sym == "_CGContextStrokeLineSegments") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        uint32_t points = a.u();
        uint32_t count = a.u();
        uint64_t span = static_cast<uint64_t>(count) * 8;
        if (c && points && count &&
            memory.regionEnd(points) >= static_cast<uint64_t>(points) + span) {
            std::vector<CGPoint> pts(count);
            for (uint32_t i = 0; i < count; ++i) {
                pts[i] = CGPointMake(memory.read<float>(points + i * 8),
                                     memory.read<float>(points + i * 8 + 4));
            }
            CGContextStrokeLineSegments(c, pts.data(), count);
        }
        return true;
    }
    if (sym == "_CGContextSetLineWidth") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        CGFloat w = a.cgf();
        if (c) CGContextSetLineWidth(c, w);
        return true;
    }
    if (sym == "_CGContextSetStrokeColorSpace") {
        ++calls_;
        auto c = static_cast<CGContextRef>(obj(a.u()));
        auto cs = static_cast<CGColorSpaceRef>(obj(a.u()));
        if (c && cs) CGContextSetStrokeColorSpace(c, cs);
        return true;
    }
