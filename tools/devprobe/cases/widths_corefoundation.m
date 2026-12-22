// Widths across the boundary, CoreFoundation's and its neighbours': a value
// handed over by address whose type another argument names -- a
// CFNumberType, a CGPDFObjectType, a paragraph style's specifier -- is as
// many bytes as that type is wide in the caller's world. A CGFloat, a long,
// a CFIndex and an NSInteger are four bytes in the guest and eight on the
// host, and so is a pointer; the fence (devprobe.h) shows a read or a write
// of the host's width.

#import <CoreFoundation/CoreFoundation.h>
#import <CoreText/CoreText.h>

#import "devprobe.h"

static void getValue(DPCase *c, const char *name, CFNumberRef n, CFNumberType type, size_t width) {
    DPFence f;
    void *slot = DPFenceArm(&f);
    Boolean ok = CFNumberGetValue(n, type, slot);
    NSString *value;
    if (type == kCFNumberCGFloatType) {
        CGFloat v;
        memcpy(&v, slot, sizeof v);
        value = DPJDouble(v);
    } else if (type == kCFNumberLongType) {
        long v;
        memcpy(&v, slot, sizeof v);
        value = DPJInt(v);
    } else {
        NSInteger v;
        memcpy(&v, slot, sizeof v);
        value = DPJInt(v);
    }
    DPReport(c, name, ok, DPFenceHex(&f, width),
             DPJObject(@"returned", DPJBool(ok), @"value", value,
                       @"type", DPJInt(CFNumberGetType(n)), @"byteSize", DPJInt(CFNumberGetByteSize(n)),
                       @"isFloat", DPJBool(CFNumberIsFloatType(n)), nil));
}

DP_CASE(cfnumber_get_value, abi) {
    CGFloat f = 1.5;
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberCGFloatType, &f);
    getValue(c, "CFNumberGetValue.CGFloat:1.5", n, kCFNumberCGFloatType, sizeof(CGFloat));
    CFRelease(n);

    long l = 7;
    n = CFNumberCreate(NULL, kCFNumberLongType, &l);
    getValue(c, "CFNumberGetValue.Long:7", n, kCFNumberLongType, sizeof(long));
    CFRelease(n);

    NSInteger i = -7;
    n = CFNumberCreate(NULL, kCFNumberNSIntegerType, &i);
    getValue(c, "CFNumberGetValue.NSInteger:-7", n, kCFNumberNSIntegerType, sizeof(NSInteger));
    CFRelease(n);
}

// Every CFNumberType, made of a value written at the caller's width of the
// type into a fence, and read back as every CFNumberType into a fence: what
// the number says it is (its type, its byte size, -objCType), and for each
// read whether it was exact and the bytes written, with a word either side.
// A long, a CFIndex, an NSInteger and a CGFloat are four bytes to the caller
// and eight to the host; a number made of them reads eight bytes of the
// fence if it is made at the host's width, and a read of them writes over
// the word after.

static const char *const kNumberTypes[] = {
    "", "SInt8", "SInt16", "SInt32", "SInt64", "Float32", "Float64", "Char", "Short",
    "Int", "Long", "LongLong", "Float", "Double", "CFIndex", "NSInteger", "CGFloat",
};

// The caller's width of each type, and whether it is a real: what the C type
// the name stands for is in this binary.
static size_t numberWidth(CFNumberType t, BOOL *real) {
    *real = NO;
    switch (t) {
        case kCFNumberSInt8Type: return sizeof(SInt8);
        case kCFNumberSInt16Type: return sizeof(SInt16);
        case kCFNumberSInt32Type: return sizeof(SInt32);
        case kCFNumberSInt64Type: return sizeof(SInt64);
        case kCFNumberFloat32Type: *real = YES; return sizeof(Float32);
        case kCFNumberFloat64Type: *real = YES; return sizeof(Float64);
        case kCFNumberCharType: return sizeof(char);
        case kCFNumberShortType: return sizeof(short);
        case kCFNumberIntType: return sizeof(int);
        case kCFNumberLongType: return sizeof(long);
        case kCFNumberLongLongType: return sizeof(long long);
        case kCFNumberFloatType: *real = YES; return sizeof(float);
        case kCFNumberDoubleType: *real = YES; return sizeof(double);
        case kCFNumberCFIndexType: return sizeof(CFIndex);
        case kCFNumberNSIntegerType: return sizeof(NSInteger);
        case kCFNumberCGFloatType: *real = YES; return sizeof(CGFloat);
        default: return 0;
    }
}

// `value` at the caller's width of `t`, in place.
static void putNumber(void *slot, CFNumberType t, double value) {
    BOOL real;
    size_t w = numberWidth(t, &real);
    if (real && w == 4) {
        float f = (float)value;
        memcpy(slot, &f, 4);
    } else if (real) {
        memcpy(slot, &value, 8);
    } else {
        long long v = (long long)value;
        memcpy(slot, &v, w);  // little-endian: the low bytes
    }
}

static NSString *numberReads(CFNumberRef n) {
    NSMutableArray *reads = [NSMutableArray array];
    for (CFNumberType r = kCFNumberSInt8Type; r <= kCFNumberMaxType; r++) {
        BOOL real;
        size_t w = numberWidth(r, &real);
        DPFence f;
        void *slot = DPFenceArm(&f);
        Boolean exact = CFNumberGetValue(n, r, slot);
        [reads addObject:DPJObject(@"as", DPJCStr(kNumberTypes[r]), @"exact", DPJBool(exact),
                                   @"bytes", DPJStr(DPFenceHex(&f, w)), nil)];
    }
    return DPJArray(reads);
}

static void makeAndRead(DPCase *c, CFNumberType t, double value, const char *label) {
    BOOL real;
    size_t w = numberWidth(t, &real);
    DPFence made;
    void *slot = DPFenceArm(&made);
    putNumber(slot, t, value);
    CFNumberRef n = CFNumberCreate(NULL, t, slot);
    char name[96];
    snprintf(name, sizeof name, "CFNumberCreate.%s:%s", kNumberTypes[t], label);
    if (!n) {
        DPReport(c, name, NO, DPFenceHex(&made, w), nil);
        return;
    }
    DPReport(c, name, YES, DPFenceHex(&made, w),
             DPJObject(@"type", DPJInt(CFNumberGetType(n)), @"byteSize", DPJInt(CFNumberGetByteSize(n)),
                       @"isFloat", DPJBool(CFNumberIsFloatType(n)),
                       @"objCType", DPJCStr([(__bridge NSNumber *)n objCType]),
                       @"reads", numberReads(n), nil));
    CFRelease(n);
}

DP_CASE(cfnumber_every_type, abi) {
    for (CFNumberType t = kCFNumberSInt8Type; t <= kCFNumberMaxType; t++) {
        BOOL real;
        numberWidth(t, &real);
        makeAndRead(c, t, real ? 1.5 : -7, real ? "1.5" : "-7");
    }
    // Wider than four bytes, and a real a float cannot hold.
    makeAndRead(c, kCFNumberSInt64Type, 5000000000.0, "5000000000");
    makeAndRead(c, kCFNumberDoubleType, 0.1, "0.1");
}

// A formatter spells a value it is handed by address and type, read at the
// caller's width of the type. An iPhone 5 on iOS 9 makes nothing of
// kCFNumberNSIntegerType and kCFNumberCGFloatType, and that is what each of
// those two is held to.
DP_CASE(cfnumber_formatter_string_with_value, abi) {
    CFLocaleRef locale = CFLocaleCreate(NULL, CFSTR("en_US_POSIX"));
    CFNumberFormatterRef f = CFNumberFormatterCreate(NULL, locale, kCFNumberFormatterDecimalStyle);
    const CFNumberType types[] = {kCFNumberSInt8Type, kCFNumberLongType, kCFNumberCFIndexType,
                                  kCFNumberNSIntegerType, kCFNumberCGFloatType, kCFNumberSInt64Type,
                                  kCFNumberFloat64Type};
    for (size_t i = 0; i < sizeof types / sizeof types[0]; i++) {
        BOOL real;
        size_t w = numberWidth(types[i], &real);
        DPFence fence;
        void *slot = DPFenceArm(&fence);
        putNumber(slot, types[i], real ? 1.5 : -7);
        CFStringRef s = CFNumberFormatterCreateStringWithValue(NULL, f, types[i], slot);
        char name[96];
        snprintf(name, sizeof name, "CFNumberFormatterCreateStringWithValue.%s:%s", kNumberTypes[types[i]],
                 real ? "1.5" : "-7");
        const BOOL none = types[i] == kCFNumberNSIntegerType || types[i] == kCFNumberCGFloatType;
        DPReport(c, name, none ? s == NULL : s != NULL, DPFenceHex(&fence, w),
                 DPJObject(@"string", DPJStr((__bridge NSString *)s), nil));
        if (s) CFRelease(s);
    }
    CFRelease(f);
    CFRelease(locale);
}

// A PDF object's value, written through a pointer at the width of the type
// asked: an integer is a long and a real a CGFloat, four bytes each to the
// caller; a name is a pointer to a C string; a string, an array and a
// dictionary a reference. The document is made here, a catalog holding one
// of each.
static NSData *pdfOfEachKind(void) {
    NSMutableData *d = [NSMutableData data];
    void (^put)(NSString *) = ^(NSString *s) {
        [d appendData:[s dataUsingEncoding:NSASCIIStringEncoding]];
    };
    NSString *catalog = @"<< /Type /Catalog /Pages 2 0 R /DPInteger 7 /DPReal 1.5 /DPBoolean true "
                        @"/DPName /DevProbe /DPString (probe) /DPArray [1 2 3] /DPDictionary << /K 1 >> >>";
    NSArray *objects = @[
        catalog,
        @"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
    ];
    NSMutableArray *offsets = [NSMutableArray array];
    put(@"%PDF-1.4\n");
    for (NSUInteger i = 0; i < objects.count; i++) {
        [offsets addObject:@(d.length)];
        put([NSString stringWithFormat:@"%lu 0 obj\n%@\nendobj\n", (unsigned long)i + 1, objects[i]]);
    }
    NSUInteger xref = d.length;
    put([NSString stringWithFormat:@"xref\n0 %lu\n0000000000 65535 f \n", (unsigned long)objects.count + 1]);
    for (NSNumber *o in offsets) put([NSString stringWithFormat:@"%010lu 00000 n \n", (unsigned long)o.unsignedIntegerValue]);
    put([NSString stringWithFormat:@"trailer\n<< /Size %lu /Root 1 0 R >>\nstartxref\n%lu\n%%%%EOF\n",
                                   (unsigned long)objects.count + 1, (unsigned long)xref]);
    return d;
}

// `ok` is whether the answer was the one the device gave, `returns`: a real
// asked as an integer is refused, an integer asked as a real converted.
static void pdfValue(DPCase *c, CGPDFDictionaryRef catalog, const char *key, CGPDFObjectType asked,
                     const char *as, bool returns) {
    char name[96];
    snprintf(name, sizeof name, "CGPDFObjectGetValue.%s:%s", key, as);
    CGPDFObjectRef o = NULL;
    if (!CGPDFDictionaryGetObject(catalog, key, &o) || !o) {
        DPReport(c, name, NO, nil, DPJObject(@"found", DPJBool(NO), nil));
        return;
    }
    DPFence f;
    void *slot = DPFenceArm(&f);
    bool ok = CGPDFObjectGetValue(o, asked, slot);
    NSString *what = @"null";
    if (ok && asked == kCGPDFObjectTypeInteger) what = DPJInt(*(CGPDFInteger *)slot);
    if (ok && asked == kCGPDFObjectTypeReal) what = DPJDouble(*(CGPDFReal *)slot);
    if (ok && asked == kCGPDFObjectTypeBoolean) what = DPJInt(*(CGPDFBoolean *)slot);
    if (ok && asked == kCGPDFObjectTypeName) what = DPJCStr(*(const char **)slot);
    if (ok && asked == kCGPDFObjectTypeString)
        what = DPJInt((long long)CGPDFStringGetLength(*(CGPDFStringRef *)slot));
    if (ok && asked == kCGPDFObjectTypeArray) what = DPJInt((long long)CGPDFArrayGetCount(*(CGPDFArrayRef *)slot));
    if (ok && asked == kCGPDFObjectTypeDictionary)
        what = DPJInt((long long)CGPDFDictionaryGetCount(*(CGPDFDictionaryRef *)slot));
    // A name, a string, an array and a dictionary are written as a pointer.
    const BOOL pointer = asked == kCGPDFObjectTypeName || asked == kCGPDFObjectTypeString ||
                         asked == kCGPDFObjectTypeArray || asked == kCGPDFObjectTypeDictionary;
    DPReport(c, name, ok == returns, pointer ? DPFencePointerHex(&f, 8) : DPFenceHex(&f, 8),
             DPJObject(@"objectType", DPJInt(CGPDFObjectGetType(o)), @"returned", DPJBool(ok),
                       @"value", what, nil));
}

DP_CASE(cgpdf_object_get_value, abi) {
    NSData *pdf = pdfOfEachKind();
    CGDataProviderRef p = CGDataProviderCreateWithCFData((__bridge CFDataRef)pdf);
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithProvider(p);
    CGDataProviderRelease(p);
    CGPDFDictionaryRef catalog = doc ? CGPDFDocumentGetCatalog(doc) : NULL;
    if (!catalog) {
        DPReport(c, "CGPDFObjectGetValue.catalog", NO, nil, DPJObject(@"document", DPJBool(doc != NULL), nil));
        if (doc) CGPDFDocumentRelease(doc);
        return;
    }
    pdfValue(c, catalog, "DPInteger", kCGPDFObjectTypeInteger, "Integer", true);
    pdfValue(c, catalog, "DPInteger", kCGPDFObjectTypeReal, "Real", true);
    pdfValue(c, catalog, "DPReal", kCGPDFObjectTypeReal, "Real", true);
    pdfValue(c, catalog, "DPReal", kCGPDFObjectTypeInteger, "Integer", false);
    pdfValue(c, catalog, "DPBoolean", kCGPDFObjectTypeBoolean, "Boolean", true);
    pdfValue(c, catalog, "DPName", kCGPDFObjectTypeName, "Name", true);
    pdfValue(c, catalog, "DPString", kCGPDFObjectTypeString, "String", true);
    pdfValue(c, catalog, "DPArray", kCGPDFObjectTypeArray, "Array", true);
    pdfValue(c, catalog, "DPDictionary", kCGPDFObjectTypeDictionary, "Dictionary", true);
    CGPDFDocumentRelease(doc);
}

// A paragraph style's value, asked with the caller's size of its type: a
// CGFloat is four bytes to the caller, the tab stops a reference, the line
// bounds options an unsigned long; an alignment, a line break mode and a
// writing direction a byte. And a size smaller than the type, and a
// specifier there is none of.
// `ok` is whether the answer was the one the device gave, `returns`: a size
// smaller than the type and a specifier there is none of are refused, and
// the buffer is left as it was.
// `real` says the value is a CGFloat; four bytes that are not -- the line
// bounds options -- are read as the integer they are. Read as a CGFloat,
// kCTLineBoundsUseOpticalBounds (0x10) was a denormal single, which the
// device answered as 0 -- flushed to zero, it seems, as it was widened to a
// double -- and Purple Emulator as 2.2420775429197073e-44;
// cases/floating_point.m measures which.
static void paragraphValue(DPCase *c, CTParagraphStyleRef style, CTParagraphStyleSpecifier spec,
                           const char *label, size_t size, bool real, bool returns) {
    char name[96];
    snprintf(name, sizeof name, "CTParagraphStyleGetValueForSpecifier.%s:%zu", label, size);
    DPFence f;
    void *slot = DPFenceArm(&f);
    bool ok = CTParagraphStyleGetValueForSpecifier(style, spec, size, slot);
    NSString *what = @"null";
    if (ok && real && size == sizeof(CGFloat)) what = DPJDouble(*(CGFloat *)slot);
    if (ok && !real && size == sizeof(uint32_t)) what = DPJUInt(*(uint32_t *)slot);
    if (ok && size == 1) what = DPJInt(*(uint8_t *)slot);
    DPReport(c, name, ok == returns, DPFenceHex(&f, 8),
             DPJObject(@"returned", DPJBool(ok), @"value", what, nil));
}

DP_CASE(ctparagraphstyle_get_value_for_specifier, abi) {
    CGFloat head = 12.5, multiple = 1.25, spacing = 3;
    CTTextAlignment alignment = kCTTextAlignmentCenter;
    CTWritingDirection direction = kCTWritingDirectionRightToLeft;
    CTLineBoundsOptions bounds = kCTLineBoundsUseOpticalBounds;
    CTTextTabRef tab = CTTextTabCreate(kCTTextAlignmentLeft, 40, NULL);
    CFArrayRef tabs = CFArrayCreate(NULL, (const void **)&tab, 1, &kCFTypeArrayCallBacks);
    CTParagraphStyleSetting settings[] = {
        {kCTParagraphStyleSpecifierHeadIndent, sizeof head, &head},
        {kCTParagraphStyleSpecifierLineHeightMultiple, sizeof multiple, &multiple},
        {kCTParagraphStyleSpecifierParagraphSpacing, sizeof spacing, &spacing},
        {kCTParagraphStyleSpecifierAlignment, sizeof alignment, &alignment},
        {kCTParagraphStyleSpecifierBaseWritingDirection, sizeof direction, &direction},
        {kCTParagraphStyleSpecifierLineBoundsOptions, sizeof bounds, &bounds},
        {kCTParagraphStyleSpecifierTabStops, sizeof tabs, &tabs},
    };
    CTParagraphStyleRef style = CTParagraphStyleCreate(settings, sizeof settings / sizeof settings[0]);
    if (!style) {
        DPReport(c, "CTParagraphStyleCreate", NO, nil, nil);
    } else {
        paragraphValue(c, style, kCTParagraphStyleSpecifierHeadIndent, "HeadIndent", sizeof(CGFloat), true,
                       true);
        paragraphValue(c, style, kCTParagraphStyleSpecifierLineHeightMultiple, "LineHeightMultiple",
                       sizeof(CGFloat), true, true);
        paragraphValue(c, style, kCTParagraphStyleSpecifierParagraphSpacing, "ParagraphSpacing",
                       sizeof(CGFloat), true, true);
        paragraphValue(c, style, kCTParagraphStyleSpecifierTailIndent, "TailIndent", sizeof(CGFloat), true,
                       true);
        paragraphValue(c, style, kCTParagraphStyleSpecifierHeadIndent, "HeadIndent", 2, true, false);
        paragraphValue(c, style, kCTParagraphStyleSpecifierAlignment, "Alignment", 1, false, true);
        paragraphValue(c, style, kCTParagraphStyleSpecifierBaseWritingDirection, "BaseWritingDirection", 1,
                       false, true);
        paragraphValue(c, style, kCTParagraphStyleSpecifierLineBoundsOptions, "LineBoundsOptions",
                       sizeof(CTLineBoundsOptions), false, true);
        paragraphValue(c, style, (CTParagraphStyleSpecifier)99, "Specifier99", sizeof(CGFloat), true, false);
        // The tab stops: a reference, whose count is read through it.
        DPFence f;
        void *slot = DPFenceArm(&f);
        bool ok = CTParagraphStyleGetValueForSpecifier(style, kCTParagraphStyleSpecifierTabStops,
                                                       sizeof(CFArrayRef), slot);
        CFArrayRef got = ok ? *(CFArrayRef *)slot : NULL;
        DPReport(c, "CTParagraphStyleGetValueForSpecifier.TabStops", ok, DPFencePointerHex(&f, 8),
                 DPJObject(@"returned", DPJBool(ok), @"count", DPJInt(got ? CFArrayGetCount(got) : -1), nil));
        CFRelease(style);
    }
    CFRelease(tabs);
    CFRelease(tab);
}

// A style of every specifier, each value given at the caller's width of its
// type -- a CGFloat four bytes, an alignment, a line break mode and a writing
// direction one, the line bounds options four, the tab stops a reference --
// and each asked back with that size into a fence: what the style was made
// of is what it answers.
DP_CASE(ctparagraphstyle_every_specifier, abi) {
    const CGFloat first = 1.5, head = 12.5, tail = -3, interval = 36, multiple = 1.25, max_height = 40,
                  min_height = 10, spacing = 3, before = 4, max_spacing = 5, min_spacing = 1, adjustment = 0.5;
    const CTTextAlignment alignment = kCTTextAlignmentCenter;
    const CTLineBreakMode lines = kCTLineBreakByTruncatingTail;
    const CTWritingDirection direction = kCTWritingDirectionRightToLeft;
    const CTLineBoundsOptions bounds = kCTLineBoundsUseOpticalBounds;
    CTTextTabRef tab = CTTextTabCreate(kCTTextAlignmentRight, 72, NULL);
    CFArrayRef tabs = CFArrayCreate(NULL, (const void **)&tab, 1, &kCFTypeArrayCallBacks);
    const struct {
        CTParagraphStyleSpecifier spec;
        const char *name;
        size_t size;
        const void *value;
    } all[] = {
        {kCTParagraphStyleSpecifierAlignment, "Alignment", sizeof alignment, &alignment},
        {kCTParagraphStyleSpecifierFirstLineHeadIndent, "FirstLineHeadIndent", sizeof first, &first},
        {kCTParagraphStyleSpecifierHeadIndent, "HeadIndent", sizeof head, &head},
        {kCTParagraphStyleSpecifierTailIndent, "TailIndent", sizeof tail, &tail},
        {kCTParagraphStyleSpecifierTabStops, "TabStops", sizeof tabs, &tabs},
        {kCTParagraphStyleSpecifierDefaultTabInterval, "DefaultTabInterval", sizeof interval, &interval},
        {kCTParagraphStyleSpecifierLineBreakMode, "LineBreakMode", sizeof lines, &lines},
        {kCTParagraphStyleSpecifierLineHeightMultiple, "LineHeightMultiple", sizeof multiple, &multiple},
        {kCTParagraphStyleSpecifierMaximumLineHeight, "MaximumLineHeight", sizeof max_height, &max_height},
        {kCTParagraphStyleSpecifierMinimumLineHeight, "MinimumLineHeight", sizeof min_height, &min_height},
        {kCTParagraphStyleSpecifierParagraphSpacing, "ParagraphSpacing", sizeof spacing, &spacing},
        {kCTParagraphStyleSpecifierParagraphSpacingBefore, "ParagraphSpacingBefore", sizeof before, &before},
        {kCTParagraphStyleSpecifierBaseWritingDirection, "BaseWritingDirection", sizeof direction, &direction},
        {kCTParagraphStyleSpecifierMaximumLineSpacing, "MaximumLineSpacing", sizeof max_spacing, &max_spacing},
        {kCTParagraphStyleSpecifierMinimumLineSpacing, "MinimumLineSpacing", sizeof min_spacing, &min_spacing},
        {kCTParagraphStyleSpecifierLineSpacingAdjustment, "LineSpacingAdjustment", sizeof adjustment, &adjustment},
        {kCTParagraphStyleSpecifierLineBoundsOptions, "LineBoundsOptions", sizeof bounds, &bounds},
    };
    const size_t n = sizeof all / sizeof all[0];
    CTParagraphStyleSetting settings[sizeof all / sizeof all[0]];
    for (size_t i = 0; i < n; i++) settings[i] = (CTParagraphStyleSetting){all[i].spec, all[i].size, all[i].value};
    CTParagraphStyleRef style = CTParagraphStyleCreate(settings, n);
    for (size_t i = 0; style && i < n; i++) {
        char name[96];
        snprintf(name, sizeof name, "CTParagraphStyleCreate.every.%s", all[i].name);
        DPFence f;
        void *slot = DPFenceArm(&f);
        bool ok = CTParagraphStyleGetValueForSpecifier(style, all[i].spec, all[i].size, slot);
        const BOOL same = ok && (all[i].spec == kCTParagraphStyleSpecifierTabStops
                                     ? CFArrayGetCount(*(CFArrayRef *)slot) == 1
                                     : memcmp(slot, all[i].value, all[i].size) == 0);
        DPReport(c, name, same,
                 all[i].spec == kCTParagraphStyleSpecifierTabStops ? DPFencePointerHex(&f, 8) : DPFenceHex(&f, 8),
                 DPJObject(@"returned", DPJBool(ok), @"same", DPJBool(same), nil));
    }
    if (!style) DPReport(c, "CTParagraphStyleCreate.every", NO, nil, nil);
    if (style) CFRelease(style);
    CFRelease(tabs);
    CFRelease(tab);
}
