// Part of core/host/m32run.cpp: --cgdevice.
//
// What CoreGraphics on an iPhone of iOS 9 answers where this host's answers
// otherwise, as the bridge answers it: each of the CgBridge functions the
// calls of the phone's half end in, asked here with what the device's
// probe asked (tools/devprobe/cases/fw_graphics.m and floating_point.m).
// tests/checks/coregraphics.py holds the lines to the iPhone 5's answers.
//
// The calls themselves -- _CGBitmapContextCreate, _CGColorSpaceCreateWithName,
// _UIImagePNGRepresentation and the rest -- are in the half of the bridge
// built for the phone; what they end in is in the half built here too.
namespace cgdeviceprobe {

void say(const std::string& label, const std::string& value) {
    printf("  %-52s  %s\n", label.c_str(), value.c_str());
}

std::string hex(const uint8_t* p, size_t n) {
    std::string out;
    char b[3];
    for (size_t i = 0; i < n; ++i) {
        snprintf(b, sizeof b, "%02x", p[i]);
        out += b;
    }
    return out;
}

std::string hex32(uint32_t v) {
    char b[16];
    snprintf(b, sizeof b, "0x%08x", v);
    return b;
}

// What an image leaves drawn 1:1 into a context of the device's RGB,
// premultiplied last, over nothing -- the probe's rendered().
std::string drawn(CGImageRef img) {
    if (!img) return "null";
    const size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    std::vector<uint8_t> buf(w * h * 4);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cx = CGBitmapContextCreate(buf.data(), w, h, 8, w * 4, rgb,
                                            static_cast<uint32_t>(kCGImageAlphaPremultipliedLast));
    CGColorSpaceRelease(rgb);
    if (!cx) return "null";
    CGContextDrawImage(cx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(cx);
    return hex(buf.data(), buf.size());
}

// The two images of the probe's fw_images.h whose drawing differed: sixteen
// bits a channel, and RGB with gAMA 1.0.
const uint8_t kPngRgba16[104] = {
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x02, 0x10, 0x06, 0x00, 0x00, 0x00, 0xcd, 0xe4, 0xba,
    0x59, 0x00, 0x00, 0x00, 0x2f, 0x49, 0x44, 0x41, 0x54, 0x78, 0xda, 0x63, 0xf8, 0x2f, 0xc4, 0x60,
    0xc2, 0x20, 0xd4, 0x00, 0xc4, 0xff, 0xa1, 0x98, 0xc1, 0x04, 0x2c, 0xf6, 0x1f, 0xc8, 0xf9, 0x2f,
    0xe4, 0x60, 0x72, 0x42, 0x28, 0xc5, 0xc4, 0x48, 0xe8, 0x84, 0x09, 0x97, 0x90, 0x88, 0x89, 0x9c,
    0x10, 0xa3, 0x09, 0x00, 0x5f, 0x95, 0x0d, 0x65, 0xf6, 0x6d, 0xef, 0x1e, 0x00, 0x00, 0x00, 0x00,
    0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
};
const uint8_t kPngRgb8Gamma1[97] = {
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x02, 0x08, 0x02, 0x00, 0x00, 0x00, 0x12, 0x16, 0xf1,
    0x4d, 0x00, 0x00, 0x00, 0x04, 0x67, 0x41, 0x4d, 0x41, 0x00, 0x01, 0x86, 0xa0, 0x31, 0xe8, 0x96,
    0x5f, 0x00, 0x00, 0x00, 0x18, 0x49, 0x44, 0x41, 0x54, 0x78, 0xda, 0x63, 0xf8, 0xcf, 0xc0, 0xc0,
    0x00, 0xc1, 0xff, 0xff, 0xff, 0x3f, 0x91, 0x62, 0xc4, 0x25, 0x22, 0x07, 0x00, 0x4c, 0x9f, 0x07,
    0x95, 0xbb, 0x4f, 0xf3, 0xec, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60,
    0x82,
};

// The PNG today's UIImagePNGRepresentation made of the probe's 3x2 RGBA
// image under Purple Emulator (fw.graphics.encode.PNG.rgba, the
// emulator's answer): an eXIf of 120 bytes and a pHYs of 72 dots an inch
// among the device's chunks.
const char kTodaysPng[] =
    "89504e470d0a1a0a0000000d49484452000000030000000208060000009d74661a000000017352474200aece1ce900"
    "000078655849664d4d002a000000080005011200030000000100010000011a0005000000010000004a011b00050000"
    "00010000005201280003000000010002000087690004000000010000005a0000000000000048000000010000004800"
    "0000010002a00200040000000100000003a0030004000000010000000200000000d64c9258000000097048597300"
    "000b1300000b1301009a9c180000001c69444f5400000002000000000000000100000028000000010000000100000046"
    "090fa5000000001249444154181962f8cfc0d0c0f01f088100000000ffffef34910d000000134944415463f8ffffbf"
    "c38964a3130c0c0c8c007b0408e15ce07bb30000000049454e44ae426082";

std::vector<uint8_t> unhex(const char* s) {
    std::vector<uint8_t> out;
    for (size_t i = 0; s[i] && s[i + 1]; i += 2) {
        const char b[3] = {s[i], s[i + 1], 0};
        out.push_back(static_cast<uint8_t>(strtoul(b, nullptr, 16)));
    }
    return out;
}

std::string chunks(const uint8_t* p, size_t n) {
    std::string out;
    for (size_t at = 8; at + 12 <= n;) {
        const uint32_t len = static_cast<uint32_t>(p[at]) << 24 | static_cast<uint32_t>(p[at + 1]) << 16 |
                             static_cast<uint32_t>(p[at + 2]) << 8 | p[at + 3];
        if (!out.empty()) out += " ";
        out += std::string(reinterpret_cast<const char*>(p + at + 4), 4) + ":" + std::to_string(len);
        if (len > n) break;
        at += 12 + len;
    }
    return out;
}

int run() {
    hdr("what CoreGraphics on an iPhone of iOS 9 answers, as the bridge answers it");

    // The pixel formats of fw.graphics.CGBitmapContextCreate: a context of
    // 3x2 over CoreGraphics' own bytes, made or not.
    struct Format {
        const char* name;
        size_t bpc;
        uint32_t info;
        int space;  // 0 RGB, 1 grey, 2 none, 3 CMYK
    };
    const Format formats[] = {
        {"8.32.PremultipliedLast.rgb", 8, kCGImageAlphaPremultipliedLast, 0},
        {"8.32.PremultipliedFirst.rgb", 8, kCGImageAlphaPremultipliedFirst, 0},
        {"8.32.Last.rgb", 8, kCGImageAlphaLast, 0},
        {"8.32.First.rgb", 8, kCGImageAlphaFirst, 0},
        {"8.32.NoneSkipLast.rgb", 8, kCGImageAlphaNoneSkipLast, 0},
        {"8.32.NoneSkipFirst.rgb", 8, kCGImageAlphaNoneSkipFirst, 0},
        {"8.24.None.rgb", 8, kCGImageAlphaNone, 0},
        {"8.32.PremultipliedFirst|32Little.rgb", 8, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little, 0},
        {"8.32.PremultipliedLast|32Big.rgb", 8, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, 0},
        {"8.32.PremultipliedLast|32Little.rgb", 8, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Little, 0},
        {"8.32.NoneSkipFirst|32Little.rgb", 8, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, 0},
        {"8.32.NoneSkipLast|32Little.rgb", 8, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Little, 0},
        {"16.64.PremultipliedLast.rgb", 16, kCGImageAlphaPremultipliedLast, 0},
        {"16.64.PremultipliedLast|16Little.rgb", 16, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder16Little, 0},
        {"16.48.None.rgb", 16, kCGImageAlphaNone, 0},
        {"32.128.PremultipliedLast|Float.rgb", 32, kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents, 0},
        {"32.128.NoneSkipLast|Float.rgb", 32, kCGImageAlphaNoneSkipLast | kCGBitmapFloatComponents, 0},
        {"5.16.NoneSkipFirst.rgb", 5, kCGImageAlphaNoneSkipFirst, 0},
        {"5.16.NoneSkipFirst|16Little.rgb", 5, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder16Little, 0},
        {"5.16.NoneSkipLast.rgb", 5, kCGImageAlphaNoneSkipLast, 0},
        {"8.8.Only.none", 8, kCGImageAlphaOnly, 2},
        {"8.8.None.gray", 8, kCGImageAlphaNone, 1},
        {"8.16.PremultipliedLast.gray", 8, kCGImageAlphaPremultipliedLast, 1},
        {"16.16.None.gray", 16, kCGImageAlphaNone, 1},
        {"32.32.None|Float.gray", 32, kCGImageAlphaNone | kCGBitmapFloatComponents, 1},
        {"8.32.None.cmyk", 8, kCGImageAlphaNone, 3},
        {"8.32.PremultipliedLast.gray", 8, kCGImageAlphaPremultipliedLast, 1},
        {"8.32.PremultipliedLast.none", 8, kCGImageAlphaPremultipliedLast, 2},
        {"4.4.None.gray", 4, kCGImageAlphaNone, 1},
        {"1.1.None.gray", 1, kCGImageAlphaNone, 1},
    };
    std::string made, hosts;
    for (const Format& f : formats) {
        CGColorSpaceRef s = f.space == 0   ? CGColorSpaceCreateDeviceRGB()
                            : f.space == 1 ? CGColorSpaceCreateDeviceGray()
                            : f.space == 3 ? CGColorSpaceCreateDeviceCMYK()
                                           : nullptr;
        auto c = static_cast<CGContextRef>(CgBridge::bitmapContext(nullptr, 3, 2, f.bpc, 0, (void*)s, f.info));
        CGContextRef host = CGBitmapContextCreate(nullptr, 3, 2, f.bpc, 0, s, f.info);
        if (c) {
            made += (made.empty() ? "" : " ") + std::string(f.name);
            if (f.bpc == 5)
                say(std::string("bitmap info of ") + f.name,
                    hex32(CgBridge::guestBitmapInfo(CGBitmapContextGetBitmapInfo(c))) + ", this host's " +
                        hex32(CGBitmapContextGetBitmapInfo(c)));
            CGContextRelease(c);
        }
        if (host) {
            hosts += (hosts.empty() ? "" : " ") + std::string(f.name);
            CGContextRelease(host);
        }
        if (s) CGColorSpaceRelease(s);
    }
    say("bitmap contexts made", made);
    say("...of which this host's CoreGraphics makes", hosts);

    // A grey of 0.5 in each named space, filled into a context of the device's
    // RGB -- fw.graphics.colorSpace.<name>.
    const struct {
        const char* name;
        CFStringRef value;
    } names[] = {{"kCGColorSpaceSRGB", kCGColorSpaceSRGB},
                 {"kCGColorSpaceGenericRGB", kCGColorSpaceGenericRGB},
                 {"kCGColorSpaceGenericGray", kCGColorSpaceGenericGray},
                 {"kCGColorSpaceGenericCMYK", kCGColorSpaceGenericCMYK},
                 {"kCGColorSpaceGenericRGBLinear", kCGColorSpaceGenericRGBLinear},
                 {"kCGColorSpaceAdobeRGB1998", kCGColorSpaceAdobeRGB1998},
                 {"kCGColorSpaceDisplayP3", kCGColorSpaceDisplayP3},
                 {"kCGColorSpaceGenericGrayGamma2_2", kCGColorSpaceGenericGrayGamma2_2},
                 {"kCGColorSpaceITUR_709", kCGColorSpaceITUR_709}};
    static const char* const kModels[] = {"monochrome", "rgb", "cmyk", "lab", "deviceN", "indexed", "pattern"};
    for (const auto& n : names) {
        auto s = static_cast<CGColorSpaceRef>(CgBridge::namedColorSpace(n.value));
        if (!s) {
            say(std::string("colour space ") + n.name, "null");
            continue;
        }
        const size_t k = CGColorSpaceGetNumberOfComponents(s);
        CGFloat comps[5] = {0.5, 0.5, 0.5, 0.5, 1};
        if (k < 4) comps[k] = 1;
        CGColorRef col = CGColorCreate(s, comps);
        uint8_t px[4] = {0};
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef cx = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, static_cast<uint32_t>(kCGImageAlphaNoneSkipLast));
        CGColorSpaceRelease(rgb);
        CGContextSetFillColorWithColor(cx, col);
        CGContextFillRect(cx, CGRectMake(0, 0, 1, 1));
        CGContextRelease(cx);
        CGColorRelease(col);
        const int model = CGColorSpaceGetModel(s);
        say(std::string("colour space ") + n.name,
            std::string(model >= 0 && model < 7 ? kModels[model] : "?") + ", " + std::to_string(k) + ", " +
                hex(px, 4));
        CGColorSpaceRelease(s);
    }

    // Two PNGs decoded and drawn -- fw.graphics.decode.CGImageCreateWithPNGDataProvider.
    const struct {
        const char* name;
        const uint8_t* bytes;
        size_t n;
    } pngs[] = {{"png_rgba16", kPngRgba16, sizeof kPngRgba16}, {"png_rgb8_gamma1", kPngRgb8Gamma1, sizeof kPngRgb8Gamma1}};
    for (const auto& p : pngs) {
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, p.bytes, static_cast<CFIndex>(p.n));
        CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
        CGImageRef img = CGImageCreateWithPNGDataProvider(provider, nullptr, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
        CFRelease(data);
        const std::string hosts_own = drawn(img);
        img = static_cast<CGImageRef>(CgBridge::deviceSpacedImage(img));
        say(std::string("decoded ") + p.name + ", drawn", drawn(img));
        say(std::string("decoded ") + p.name + ", drawn by this host's own", hosts_own);
        if (img) CGImageRelease(img);
    }

    // Today's PNG, as the guest is handed it -- fw.graphics.encode.PNG.rgba.
    const std::vector<uint8_t> todays = unhex(kTodaysPng);
    CFDataRef in = CFDataCreate(kCFAllocatorDefault, todays.data(), static_cast<CFIndex>(todays.size()));
    auto out = static_cast<CFDataRef>(CgBridge::pngAsIOS9Wrote((void*)in));
    say("today's PNG", std::to_string(todays.size()) + " bytes, " + chunks(todays.data(), todays.size()));
    say("the PNG handed over",
        std::to_string(CFDataGetLength(out)) + " bytes, " +
            chunks(CFDataGetBytePtr(out), static_cast<size_t>(CFDataGetLength(out))));
    say("...its bytes", hex(CFDataGetBytePtr(out), static_cast<size_t>(CFDataGetLength(out))));
    CFRelease(out);
    CFRelease(in);

    // The identity scaled by the denormal 0x00000010 and 1, its "a" and the
    // flags it raised -- fp.CGAffineTransformScale:identity,denormal,1.
    float sx;
    const uint32_t raw = 0x00000010u;
    memcpy(&sx, &raw, 4);
    ios32::fpsrWrite(0);
    const CGAffineTransform t =
        CGAffineTransformScale(CGAffineTransformIdentity, CgBridge::neonInput(sx), CgBridge::neonInput(1.0f));
    const float a = CgBridge::neonResult(static_cast<float>(t.a));
    const uint32_t flags = static_cast<uint32_t>(ios32::fpsrRead()) & ios32::kFpscrFlags;
    uint32_t a_bits;
    memcpy(&a_bits, &a, 4);
    say("CGAffineTransformScale(identity, 0x00000010, 1).a", hex32(a_bits) + ", flags " + hex32(flags));
    const float host_a = static_cast<float>(CGAffineTransformScale(CGAffineTransformIdentity, sx, 1).a);
    memcpy(&a_bits, &host_a, 4);
    say("...by this host's own arithmetic", hex32(a_bits));
    // A product of two normal numbers that is a denormal: nought, with UFC.
    ios32::fpsrWrite(0);
    const float tiny = CgBridge::neonResult(static_cast<float>(
        CGAffineTransformScale(CGAffineTransformMakeScale(1e-20f, 1), 1e-20f, 1).a));
    memcpy(&a_bits, &tiny, 4);
    say("a scale of 1e-20 by 1e-20", hex32(a_bits) + ", flags " +
                                         hex32(static_cast<uint32_t>(ios32::fpsrRead()) & ios32::kFpscrFlags));
    ios32::fpsrWrite(0);
    return 0;
}

}  // namespace cgdeviceprobe
