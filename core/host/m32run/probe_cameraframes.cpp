// Part of core/host/m32run.cpp: `m32run IMAGE --camera-frames`, a camera's
// frame asked what a delegate of iOS 4 to 6 asks of one, through the bridges
// as a guest asks it, for tests/checks/libc.py to hold.
//
// The frames are the ones this side's camera draws, in the format each video
// settings a guest may give its AVCaptureVideoDataOutput asks for -- 32BGRA,
// bi-planar 4:2:0 in video range and in full range, and none -- handed over
// as a delegate is handed one: the sample buffer's token, the delivery's one
// reference, and the pixel buffer's token behind CMSampleBufferGetImageBuffer.
// Each question goes by name to the hand-written bridges and then to the
// generated table, the order dispatch tries them in, and one the generated
// table refused -- "was handed ... which is not a token this side ever gave
// out" -- is listed on the format's `refused` line. A line a question:
//
//   asked <settings>\t<format>       what cameraFormatFor makes of them
//   <format> <question>\t<answer>    a frame made for that ask
//   own <question>\t<answer>         a pixel buffer the guest made itself
//   word <question>\t<answer>        a word that is no token at all
namespace cameraframes {

constexpr uint32_t kBase = 0xB3600000u, kSpan = 0x10000u;
constexpr uint32_t kStack = kBase + 0xF000u;

inline std::string fourcc(uint32_t v) {
    std::string s;
    for (int shift = 24; shift >= 0; shift -= 8) {
        const char c = static_cast<char>((v >> shift) & 0xFF);
        s += (c >= 0x20 && c < 0x7F) ? c : '?';
    }
    return s;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter probe(img, memory, loader);
    std::set<std::string> refused, unanswered;
    auto call = [&](const char* sym, std::initializer_list<uint32_t> words) -> uint32_t {
        for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
        probe.cpu().sp() = kStack;
        uint32_t i = 0;
        for (uint32_t v : words) {
            if (i < 4) probe.cpu().r[i] = v;
            else memory.write<uint32_t>(kStack + 4 * (i - 4), v);
            ++i;
        }
        probe.cpu().lr() = 0;
        std::string serr;
        if (bridge.libc().call(sym, probe, bridge, &serr)) return probe.cpu().r[0];
        if (ios32::gen::Handler h = ios32::gen::lookup(sym)) {
            ios32::gen::Frame f(probe, memory, bridge);
            f.named(sym);
            h(f);
            if (f.refused()) refused.insert(sym);
            return probe.cpu().r[0];
        }
        unanswered.insert(sym);
        return 0;
    };
    auto say = [](const std::string& what, const std::string& v) {
        printf("  %s\t%s\n", what.c_str(), v.c_str());
    };
    auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
    auto num = [](uint32_t v) { return std::to_string(v); };
    auto listed = [](const std::set<std::string>& names) {
        std::string s;
        for (const std::string& n : names) s += (s.empty() ? "" : " ") + n;
        return s.empty() ? std::string("none") : s;
    };
    auto number = [](uint32_t v) {
        const int32_t i = static_cast<int32_t>(v);
        return CFNumberCreate(nullptr, kCFNumberSInt32Type, &i);
    };
    // Video settings as a guest builds them: a dictionary with the pixel
    // format's key, holding `value`, or with nothing in it.
    auto settings = [](CFTypeRef value) {
        const void* keys[] = {kCVPixelBufferPixelFormatTypeKey};
        const void* values[] = {value};
        return CFDictionaryCreate(nullptr, keys, values, value ? 1 : 0,
                                  &kCFTypeDictionaryKeyCallBacks,
                                  &kCFTypeDictionaryValueCallBacks);
    };

    const uint32_t kBGRA = kCVPixelFormatType_32BGRA;
    const uint32_t k420v = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    const uint32_t k420f = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;

    // ---- what the stand-in makes for each ask.
    {
        struct Ask {
            const char* label;
            CFTypeRef value;  // the key's value, or null for an empty dictionary
            bool dictionary;
        };
        CFNumberRef bgra = number(kBGRA), v = number(k420v), f = number(k420f);
        CFNumberRef uyvy = number(kCVPixelFormatType_422YpCbCr8);
        CFStringRef text = CFSTR("BGRA");
        const Ask asks[] = {
            {"nothing", nullptr, false},  {"an empty dictionary", nullptr, true},
            {"BGRA", bgra, true},         {"420v", v, true},
            {"420f", f, true},            {"2vuy", uyvy, true},
            {"a string", text, true},
        };
        for (const Ask& a : asks) {
            CFDictionaryRef d = a.dictionary ? settings(a.value) : nullptr;
            say(std::string("asked ") + a.label, fourcc(ObjCBridge::cameraFormatFor(d)));
            if (d) CFRelease(d);
        }
        CFRelease(bgra);
        CFRelease(v);
        CFRelease(f);
        CFRelease(uyvy);
    }
    say("asked before any settings", fourcc(bridge.fakeCameraFormat()));

    const uint32_t outs = kBase + 0x100;  // four extended-pixel words
    const uint32_t dims = kBase + 0x140;  // a CMVideoDimensions
    const uint32_t slot = kBase + 0x150;  // a creation's out-parameter
    uint64_t n = 0;
    // The frame a delegate would be handed now, made for the settings asked
    // last, and its sample buffer's token.
    auto deliver = [&]() -> uint32_t {
        void* frame = bridge.drawFakeCameraFrameForProbe(n++, bridge.fakeCameraFormat());
        if (!frame) return 0;
        const uint32_t token = bridge.takeCameraFrameForProbe(frame);
        CFRelease((CFTypeRef)frame);
        return token;
    };

    struct Format {
        const char* label;
        uint32_t asked;  // 0: the settings name no format
    };
    const Format formats[] = {{"BGRA", kBGRA}, {"420v", k420v}, {"420f", k420f}, {"none", 0}};
    for (const Format& fm : formats) {
        refused.clear();
        unanswered.clear();
        const std::string at = std::string(fm.label) + " ";
        {
            CFNumberRef value = fm.asked ? number(fm.asked) : nullptr;
            CFDictionaryRef d = settings(value);
            bridge.noteCameraSettings(d);
            CFRelease(d);
            if (value) CFRelease(value);
        }
        // The band is drawn from row 7n of the n-th frame.
        const uint32_t band = static_cast<uint32_t>((n * 7) % 480) + 10;
        const uint32_t st = deliver();
        if (!st) {
            say(at + "frame", "none made");
            continue;
        }
        const uint32_t pt = call("_CMSampleBufferGetImageBuffer", {st});
        say(at + "image buffer is the frame's", yes(pt && pt == bridge.cameraPixelToken()));
        const uint32_t format = call("_CVPixelBufferGetPixelFormatType", {pt});
        say(at + "format", fourcc(format));
        const uint32_t planes = call("_CVPixelBufferGetPlaneCount", {pt});
        say(at + "planar, planes",
            num(call("_CVPixelBufferIsPlanar", {pt})) + ", " + num(planes));
        const uint32_t w = call("_CVPixelBufferGetWidth", {pt});
        const uint32_t h = call("_CVPixelBufferGetHeight", {pt});
        const uint32_t bpr = call("_CVPixelBufferGetBytesPerRow", {pt});
        say(at + "size", num(w) + "x" + num(h));
        // Each plane: its size, and whether a row of it has room for its
        // pixels -- a byte of luma, or a byte each of Cb and Cr.
        uint32_t rows = 0;
        for (uint32_t i = 0; i < planes; ++i) {
            const uint32_t pw = call("_CVPixelBufferGetWidthOfPlane", {pt, i});
            const uint32_t ph = call("_CVPixelBufferGetHeightOfPlane", {pt, i});
            const uint32_t pb = call("_CVPixelBufferGetBytesPerRowOfPlane", {pt, i});
            say(at + "plane " + num(i), num(pw) + "x" + num(ph) +
                                            (pb >= pw * (i ? 2 : 1) ? "" : ", its rows too short"));
            rows += ph * pb;
        }
        if (!planes) say(at + "bytes per row covers a row", yes(bpr >= w * 4));
        say(at + "data size covers the rows",
            yes(call("_CVPixelBufferGetDataSize", {pt}) >= (planes ? rows : h * bpr)));
        for (uint32_t i = 0; i < 4; ++i) memory.write<uint32_t>(outs + 4 * i, 0xA5A5A5A5u);
        call("_CVPixelBufferGetExtendedPixels", {pt, outs, outs + 4, outs + 8, outs + 12});
        say(at + "extended pixels", num(memory.read<uint32_t>(outs)) + " " +
                                        num(memory.read<uint32_t>(outs + 4)) + " " +
                                        num(memory.read<uint32_t>(outs + 8)) + " " +
                                        num(memory.read<uint32_t>(outs + 12)));
        // The pixels, through the copy the lock makes where the guest reads
        // them: one in the grey field and one in the band.
        say(at + "lock", num(call("_CVPixelBufferLockBaseAddress", {pt, kCVPixelBufferLock_ReadOnly})));
        auto byteAt = [&](uint32_t a) { return num(a ? memory.read<uint8_t>(a) : 0); };
        if (!planes) {
            const uint32_t base = call("_CVPixelBufferGetBaseAddress", {pt});
            for (uint32_t y : {200u, band}) {
                const uint32_t p = base ? base + y * bpr + 100 * 4 : 0;
                say(at + "pixel 100," + (y == band ? std::string("band") : num(y)) + " BGRA",
                    byteAt(p) + " " + byteAt(p ? p + 1 : 0) + " " + byteAt(p ? p + 2 : 0) + " " +
                        byteAt(p ? p + 3 : 0));
            }
        } else {
            const uint32_t luma = call("_CVPixelBufferGetBaseAddressOfPlane", {pt, 0});
            const uint32_t chroma = call("_CVPixelBufferGetBaseAddressOfPlane", {pt, 1});
            const uint32_t luma_bpr = call("_CVPixelBufferGetBytesPerRowOfPlane", {pt, 0});
            const uint32_t chroma_bpr = call("_CVPixelBufferGetBytesPerRowOfPlane", {pt, 1});
            for (uint32_t y : {200u, band}) {
                const uint32_t yp = luma ? luma + y * luma_bpr + 100 : 0;
                const uint32_t cp = chroma ? chroma + (y / 2) * chroma_bpr + 50 * 2 : 0;
                say(at + "pixel 100," + (y == band ? std::string("band") : num(y)) + " Y Cb Cr",
                    byteAt(yp) + " " + byteAt(cp) + " " + byteAt(cp ? cp + 1 : 0));
            }
        }
        say(at + "unlock", num(call("_CVPixelBufferUnlockBaseAddress", {pt, kCVPixelBufferLock_ReadOnly})));
        // An attachment, which may be there or not: that it is asked at all.
        call("_CVBufferGetAttachment",
             {pt, bridge.handleFor((void*)kCVImageBufferYCbCrMatrixKey), 0});
        // The format description, by a handle, and the generated calls that
        // read it.
        const uint32_t desc = call("_CMSampleBufferGetFormatDescription", {st});
        memory.write<uint32_t>(dims, 0);
        memory.write<uint32_t>(dims + 4, 0);
        call("_CMVideoFormatDescriptionGetDimensions", {dims, desc});
        say(at + "description",
            std::string(desc && ObjCBridge::isHandle(desc) ? "a handle" : "none") + ", " +
                fourcc(call("_CMFormatDescriptionGetMediaSubType", {desc})) + ", " +
                num(memory.read<uint32_t>(dims)) + "x" + num(memory.read<uint32_t>(dims + 4)));
        // Kept by the guest past the delivery, and let go of.
        const uint32_t kept = call("_CVPixelBufferRetain", {pt});
        bridge.cameraTokenRef(st, false);
        const uint32_t held = call("_CVPixelBufferGetWidth", {pt});
        call("_CVPixelBufferRelease", {pt});
        say(at + "CVPixelBufferRetain answers it, holds the frame past the delivery, "
                 "and CVPixelBufferRelease lets it go",
            yes(kept == pt) + ", " + num(held) + ", " + num(call("_CVPixelBufferGetWidth", {pt})));
        // The next frame, the same way by CVBufferRetain and CVBufferRelease,
        // and the description it comes with.
        const uint32_t st2 = deliver();
        const uint32_t pt2 = call("_CMSampleBufferGetImageBuffer", {st2});
        const uint32_t desc2 = call("_CMSampleBufferGetFormatDescription", {st2});
        const uint32_t kept2 = call("_CVBufferRetain", {pt2});
        bridge.cameraTokenRef(st2, false);
        const uint32_t held2 = call("_CVPixelBufferGetHeight", {pt2});
        call("_CVBufferRelease", {pt2});
        say(at + "CVBufferRetain answers it, holds the frame past the delivery, "
                 "and CVBufferRelease lets it go",
            yes(st2 && kept2 == pt2) + ", " + num(held2) + ", " +
                num(call("_CVPixelBufferGetHeight", {pt2})));
        say(at + "the next frame's description is the same handle", yes(desc && desc2 == desc));
        say(at + "refused", listed(refused));
        say(at + "unanswered", listed(unanswered));
    }

    // ---- a pixel buffer the guest made: a handle of the table, asked the
    // same questions, and counted by its own retain and release.
    {
        refused.clear();
        unanswered.clear();
        memory.write<uint32_t>(slot, 0);
        call("_CVPixelBufferCreate", {0, 64, 48, kBGRA, 0, slot});
        const uint32_t pb = memory.read<uint32_t>(slot);
        void* native = pb ? bridge.objectFor(pb) : nullptr;
        say("own made", yes(native != nullptr));
        say("own format, size",
            fourcc(call("_CVPixelBufferGetPixelFormatType", {pb})) + ", " +
                num(call("_CVPixelBufferGetWidth", {pb})) + "x" +
                num(call("_CVPixelBufferGetHeight", {pb})));
        const long before = native ? CFGetRetainCount((CFTypeRef)native) : 0;
        const uint32_t kept = call("_CVPixelBufferRetain", {pb});
        const long retained = native ? CFGetRetainCount((CFTypeRef)native) : 0;
        call("_CVPixelBufferRelease", {pb});
        const long released = native ? CFGetRetainCount((CFTypeRef)native) : 0;
        say("own CVPixelBufferRetain answers it and counts, CVPixelBufferRelease gives it back",
            yes(kept == pb) + ", " + std::to_string(retained - before) + ", " +
                std::to_string(released - before));
        say("own refused", listed(refused));
    }

    // ---- a word that is no token, as the crawl's frame was before: asked,
    // answered with nothing, and nothing of this side's touched.
    {
        const uint32_t word = kBase + 0x200;
        memory.write<uint32_t>(word, 0);
        say("word format, retain",
            num(call("_CVPixelBufferGetPixelFormatType", {word})) + ", " +
                num(call("_CVPixelBufferRetain", {word})));
        call("_CVPixelBufferRelease", {word});
        say("word released", "yes");
    }
    return 0;
}

}  // namespace cameraframes
