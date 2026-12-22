// Part of core/src/bridge/cg_bridge.mm: CgBridge::foundation()'s chain: the calls whose `void *` is a value of the type another argument names.
    // A `void *` the SDK declares as nothing more is a buffer, and the
    // generator hands the callee the guest's own address for it. These are
    // the calls where it is not a buffer but one value, of a type another
    // argument names -- a CFNumberType, a CGPDFObjectType, a specifier --
    // and the type's width is the guest's: a long, a CFIndex, an NSInteger and
    // a CGFloat four bytes there and eight here, a pointer a handle of four
    // bytes there and an address of eight here. Handed the guest's address,
    // the framework read eight bytes where the guest had put four and wrote
    // eight where the guest had room for four. The generator refuses every
    // such call by name (TYPED_BY_ANOTHER_ARGUMENT in
    // tools/generate_bridges.py), and these are the ones answered by hand: the
    // value is read and written at the guest's width of the type it names,
    // and this side's framework is asked for the type of that width.

    // A token the guest was handed, of the CoreFoundation kind the call wants,
    // resolved as a generated bridge resolves one: nothing for a word that is
    // no token, or one of another kind. A kind of zero is a token that is no
    // CoreFoundation object -- a PDF object is a pointer inside its document.
    auto typedToken = [&](uint32_t g, unsigned long kind) -> void* {
        bool an_object = false;
        void* p = g ? objc.tokenFor(g, &an_object) : nullptr;
        if (p && an_object && kind && objc.tokenKindDiffers(p, kind)) return nullptr;
        return p;
    };
    // Whether `n` of the guest's bytes at `at` are there to be read or written.
    auto room = [&](uint32_t at, uint32_t n) {
        return at && n && memory.regionEnd(at) >= uint64_t(at) + n;
    };

    // (allocator, type, &value): the value read from the guest's bytes at the
    // width of the type the guest named, and the number made of the type of
    // that width (guestNumberWidth). The allocator is the default's: the null
    // one is answered before this is reached (makesWithAllocator), and a guest
    // allocator's memory is the guest's, which a number made here is not. A
    // 64-bit integer is made with an allocator of its own, which CoreFoundation
    // makes no tagged number with: it stays an SInt64 to the guest, as a
    // device leaves it, where handleFor hands over a tagged one an int holds
    // as an int.
    if (sym == "_CFNumberCreate") {
        ++calls_;
        a.u();  // the allocator
        const uint32_t type = a.u(), at = a.u();
        CFNumberType asked;
        const uint32_t width = guestNumberWidth(type, &asked);
        if (!width || !room(at, width)) {
            ret(0);
            return true;
        }
        uint8_t bytes[8] = {};
        memcpy(bytes, memory.host(at), width);
        give((void*)CFNumberCreate(asked == kCFNumberSInt64Type || asked == kCFNumberLongLongType
                                       ? kCFAllocatorMalloc
                                       : nullptr,
                                   asked, bytes));
        return true;
    }
    // (number, type, &value): written at the guest's width of the type, as
    // much as the guest's slot is and never more, and written whether or not
    // the conversion was exact, as CoreFoundation writes it. What it answers
    // is whether it was. For a real, and for an integer read as a real, that
    // is this side's answer for the type of the guest's width. For an integer
    // read as a narrower integer it is whether the value fits, which is what
    // an iPhone 5 on iOS 9 answers -- 5000000000 read as an SInt32, a long or
    // an NSInteger is not exact there, -7 read as an SInt8 is -- where this
    // side's CoreFoundation says every integer narrowing is exact.
    if (sym == "_CFNumberGetValue") {
        ++calls_;
        auto n = static_cast<CFNumberRef>(typedToken(a.u(), CFNumberGetTypeID()));
        const uint32_t type = a.u(), out = a.u();
        CFNumberType asked;
        const uint32_t width = guestNumberWidth(type, &asked);
        uint8_t bytes[16] = {};
        Boolean exact = n && width && CFNumberGetValue(n, asked, bytes);
        if (n && width && width < 8 && !CFNumberIsFloatType(n) && asked != kCFNumberFloat32Type &&
            asked != kCFNumberFloatType) {
            int64_t whole = 0;
            CFNumberGetValue(n, kCFNumberSInt64Type, &whole);
            const int64_t top = (int64_t(1) << (8 * width - 1)) - 1;
            exact = whole >= -top - 1 && whole <= top;
        }
        if (n && width && room(out, width)) memory.writeBytes(out, bytes, width);
        ret(exact ? 1 : 0);
        return true;
    }
    // (allocator, formatter, type, &value): the value read as CFNumberCreate
    // reads it, and spelt by this side's formatter. Of kCFNumberNSIntegerType
    // and kCFNumberCGFloatType the formatter of an iPhone 5 on iOS 9 makes
    // nothing -- they came after its table -- while a long and a CFIndex it
    // spells; so nothing is made of those two here either.
    if (sym == "_CFNumberFormatterCreateStringWithValue") {
        ++calls_;
        a.u();  // the allocator
        auto f = static_cast<CFNumberFormatterRef>(typedToken(a.u(), CFNumberFormatterGetTypeID()));
        const uint32_t type = a.u(), at = a.u();
        CFNumberType asked;
        const uint32_t width = guestNumberWidth(type, &asked);
        if (!f || !width || !room(at, width) || type == kCFNumberNSIntegerType || type == kCFNumberCGFloatType) {
            ret(0);
            return true;
        }
        uint8_t bytes[8] = {};
        memcpy(bytes, memory.host(at), width);
        give((void*)CFNumberFormatterCreateStringWithValue(nullptr, f, asked, bytes));
        return true;
    }

    // (object, type, &value): an integer is a long and a real a CGFloat, a
    // word each in the guest; a name a C string inside the document, given a
    // cell of the guest's (pdfNameCell); a string, an array, a dictionary and a
    // stream a token. A boolean is a byte on both sides, and the null type has
    // no value. Written only where the object is of the type asked, or is an
    // integer asked as a real, which CoreGraphics converts.
    if (sym == "_CGPDFObjectGetValue") {
        ++calls_;
        auto o = static_cast<CGPDFObjectRef>(typedToken(a.u(), 0));
        const uint32_t type = a.u(), out = a.u();
        union {
            CGPDFBoolean boolean;
            CGPDFInteger integer;
            CGPDFReal real;
            const char* name;
            const void* token;
        } value{};
        const bool got = o && CGPDFObjectGetValue(o, static_cast<CGPDFObjectType>(type), &value);
        uint32_t width = 0, word = 0;
        switch (type) {
            case kCGPDFObjectTypeBoolean:
                width = 1;
                word = value.boolean;
                break;
            case kCGPDFObjectTypeInteger:
                width = 4;
                word = static_cast<uint32_t>(static_cast<int32_t>(value.integer));
                break;
            case kCGPDFObjectTypeReal: {
                width = 4;
                const float f = static_cast<float>(value.real);
                memcpy(&word, &f, 4);
                break;
            }
            case kCGPDFObjectTypeName:
                width = 4;
                word = got ? pdfNameCell(value.name, objc, memory) : 0;
                break;
            case kCGPDFObjectTypeString:
            case kCGPDFObjectTypeArray:
            case kCGPDFObjectTypeDictionary:
            case kCGPDFObjectTypeStream:
                width = 4;
                word = got && value.token ? objc.handleFor(const_cast<void*>(value.token)) : 0;
                break;
            default:
                break;
        }
        if (got && room(out, width)) memory.writeBytes(out, &word, width);
        ret(got ? 1 : 0);
        return true;
    }

    // (settings, count): a CTParagraphStyleSetting is a specifier, a size
    // and a pointer to the value, twelve bytes to the guest and twenty-four
    // here, and the value is of the type its specifier names, at the guest's
    // width (paragraphSpecifierKind): each is read from the guest's bytes and
    // handed over at this side's. The line bounds options, the tab stops and
    // the deprecated line spacing were left out until now -- a style a guest
    // made with options of 0x10 answered 0, one with a tab stop the default
    // twelve -- and a specifier there is none of still is.
    if (sym == "_CTParagraphStyleCreate") {
        ++calls_;
        const uint32_t at = a.u();
        const uint32_t count = std::min<uint32_t>(a.u(), 64);
        std::vector<CTParagraphStyleSetting> settings;
        std::vector<CGFloat> floats(count);
        std::vector<uint8_t> bytes(count);
        std::vector<CTLineBoundsOptions> options(count);
        std::vector<const void*> refs(count);
        for (uint32_t i = 0; i < count && at; ++i) {
            const uint32_t rec = at + i * 12;
            if (!room(rec, 12)) break;
            const uint32_t spec = memory.read<uint32_t>(rec);
            const uint32_t value_at = memory.read<uint32_t>(rec + 8);
            const char kind = paragraphSpecifierKind(spec);
            const auto specifier = static_cast<CTParagraphStyleSpecifier>(spec);
            if (kind == 'b' && room(value_at, 1)) {
                bytes[i] = memory.read<uint8_t>(value_at);
                settings.push_back({specifier, sizeof bytes[i], &bytes[i]});
            } else if (kind == 'f' && room(value_at, 4)) {
                float f;
                const uint32_t bits = memory.read<uint32_t>(value_at);
                memcpy(&f, &bits, 4);
                floats[i] = f;
                settings.push_back({specifier, sizeof floats[i], &floats[i]});
            } else if (kind == 'l' && room(value_at, 4)) {
                options[i] = memory.read<uint32_t>(value_at);
                settings.push_back({specifier, sizeof options[i], &options[i]});
            } else if (kind == 'h' && room(value_at, 4)) {
                refs[i] = typedToken(memory.read<uint32_t>(value_at), CFArrayGetTypeID());
                if (refs[i]) settings.push_back({specifier, sizeof refs[i], &refs[i]});
            }
        }
        give((void*)CTParagraphStyleCreate(settings.empty() ? nullptr : settings.data(), settings.size()));
        return true;
    }

    // (style, specifier, size, &value): the specifier names the value's type.
    // An alignment, a line break mode and a writing direction are a byte on
    // both sides; the tab stops a CFArray, a handle of four bytes to the
    // guest; the line bounds options a CFOptionFlags, an unsigned long; and
    // every other specifier of the era a CGFloat. CoreText refuses a size
    // smaller than its own type's and writes no more than that type, and so
    // is asked here for its own width, answering the guest by the guest's: a
    // guest that passed sizeof(CGFloat), four, was refused outright when its
    // size went through as it was, as a guest that passes less than four is
    // refused here and on a device.
    if (sym == "_CTParagraphStyleGetValueForSpecifier") {
        ++calls_;
        auto style = static_cast<CTParagraphStyleRef>(typedToken(a.u(), CTParagraphStyleGetTypeID()));
        const uint32_t spec = a.u(), size = a.u(), out = a.u();
        const char kind = paragraphSpecifierKind(spec);
        const uint32_t width = kind == 'b' ? 1 : kind ? 4 : 0;
        const size_t native = kind == 'b' ? 1 : 8;
        uint8_t got_bytes[8] = {};
        const bool got = style && width && size >= width && room(out, width) &&
                         CTParagraphStyleGetValueForSpecifier(
                             style, static_cast<CTParagraphStyleSpecifier>(spec), native, got_bytes);
        if (got) {
            uint32_t word = got_bytes[0];
            if (kind == 'f') {
                CGFloat v;
                memcpy(&v, got_bytes, sizeof v);
                const float f = static_cast<float>(v);
                memcpy(&word, &f, 4);
            } else if (kind == 'l') {
                unsigned long v;
                memcpy(&v, got_bytes, sizeof v);
                word = static_cast<uint32_t>(v);
            } else if (kind == 'h') {
                const void* v;
                memcpy(&v, got_bytes, sizeof v);
                word = v ? objc.handleFor(const_cast<void*>(v)) : 0;
            }
            memory.writeBytes(out, &word, width);
        }
        ret(got ? 1 : 0);
        return true;
    }

    // (url, key, &value, &error): the value is a reference whatever the key,
    // written as a handle in the guest's four bytes -- the header calls it a
    // `void *`, and the guest's address went to CoreFoundation, which wrote an
    // eight-byte pointer of this side's into it -- and an error, where there
    // is one, the same.
    if (sym == "_CFURLCopyResourcePropertyForKey") {
        ++calls_;
        auto url = static_cast<CFURLRef>(typedToken(a.u(), CFURLGetTypeID()));
        auto key = static_cast<CFStringRef>(typedToken(a.u(), CFStringGetTypeID()));
        const uint32_t out = a.u(), error_at = a.u();
        CFTypeRef value = nullptr;
        CFErrorRef error = nullptr;
        const Boolean got = url && key && room(out, 4) &&
                            CFURLCopyResourcePropertyForKey(url, key, &value, error_at ? &error : nullptr);
        // Both under the Copy rule: the guest's to release, and written down
        // as its own, as a copied property of an audio file is.
        auto hand = [&](uint32_t at, const void* ref) {
            const uint32_t word = ref ? objc.handleFor(const_cast<void*>(ref)) : 0;
            memory.write<uint32_t>(at, word);
            if (word) objc.guestOwnsCreated(word);
        };
        if (got) hand(out, value);
        if (error && room(error_at, 4)) hand(error_at, error);
        ret(got ? 1 : 0);
        return true;
    }
